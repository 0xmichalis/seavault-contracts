// SPDX-License-Identifier: LicenseRef-MITNC-1.0
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ConsiderationInterface} from "seaport-types/src/interfaces/ConsiderationInterface.sol";
import {ContractOffererInterface} from "seaport-types/src/interfaces/ContractOffererInterface.sol";
import {IERC165} from "seaport-types/src/interfaces/IERC165.sol";
import {ItemType} from "seaport-types/src/lib/ConsiderationEnums.sol";
import {ReceivedItem, Schema, SpentItem} from "seaport-types/src/lib/ConsiderationStructs.sol";

import {
    MAX_POLICY_DEPTH,
    MAX_TOKEN_FLOORS,
    Seavault,
    verifyCollectionWitness
} from "./Seavault.sol";
import {IAavePool} from "./interfaces/IAavePool.sol";
import {ISeavaultHookModule} from "./interfaces/ISeavaultHookModule.sol";
import {ISeavaultYieldOffers} from "./interfaces/ISeavaultYieldOffers.sol";
import {IV3SwapRouter} from "./interfaces/IV3SwapRouter.sol";

/// @notice Shared Seaport contract offerer code executed in a factory's vaults.
contract SeavaultYieldOfferModule is ISeavaultYieldOffers {
    using SafeERC20 for IERC20;

    // Ten bid fields, two offsets, a 65-byte signature and one witness of maximum depth with the
    // most token floors.
    uint256 private constant MAX_YIELD_OFFER_CONTEXT_LENGTH =
        832 + MAX_POLICY_DEPTH * 32 + MAX_TOKEN_FLOORS * 64;
    uint24 private constant YIELD_POOL_FEE = 100;

    // ERC-7201 namespace seavault.storage.YieldOffers.
    bytes32 private constant YIELD_OFFER_STORAGE_LOCATION =
        0xc0f73b3178ea1685f0c932aeebf504e6e2efcd622ca90b4f2a40725d31d86d00;

    /// @inheritdoc ISeavaultYieldOffers
    bytes32 public constant YIELD_OFFER_TYPEHASH = keccak256(
        "YieldOffer(address vault,address collection,uint8 itemType,uint256 identifier,uint256 quantity,address paymentToken,uint256 amount,uint256 startTime,uint256 endTime,uint256 salt,bool collectionWide,uint256 counter,uint64 fundingRevision)"
    );

    ConsiderationInterface private immutable seaport;
    address private immutable wNative;
    IV3SwapRouter private immutable yieldSwapRouter;
    address private immutable usdc;
    IAavePool private immutable aavePool;

    /// @inheritdoc ISeavaultYieldOffers
    address public immutable yieldReserveToken;

    /// @inheritdoc ISeavaultYieldOffers
    address public immutable usdcYieldReserveToken;

    /// @custom:storage-location erc7201:seavault.storage.YieldOffers
    struct YieldOfferState {
        uint128 maxWstethPerWeth;
        uint64 revision;
        mapping(bytes32 digest => bool closed) closed;
    }

    /// @dev Without an Aave pool that lists `usdc_`, the module settles WETH bids only.
    constructor(
        address seaport_,
        address wNative_,
        address reserve,
        IV3SwapRouter router,
        address usdc_,
        IAavePool aavePool_
    ) {
        seaport = ConsiderationInterface(seaport_);
        wNative = wNative_;
        yieldReserveToken = reserve;
        yieldSwapRouter = router;
        usdc = usdc_;
        aavePool = aavePool_;
        usdcYieldReserveToken =
            address(aavePool_) == address(0) ? address(0) : aavePool_.getReserveAToken(usdc_);
    }

    /// @inheritdoc ISeavaultYieldOffers
    function setYieldOfferFunding(uint128 rate) external {
        if (msg.sender != Seavault(payable(address(this))).owner()) {
            revert Ownable.OwnableUnauthorizedAccount(msg.sender);
        }
        YieldOfferState storage state = _yieldOfferState();
        if (rate == state.maxWstethPerWeth) return;
        _setYieldOfferFunding(state, rate);
    }

    /// @inheritdoc ISeavaultHookModule
    /// @dev Disables wstETH funding and invalidates signed offers even when it was already
    ///      disabled. USDC bids have no setting to clear: the keeper can sign new ones against the
    ///      aUSDC the vault holds.
    function onVaultOwnershipChanged() external {
        if (msg.sender != address(this)) revert NotVault();
        _setYieldOfferFunding(_yieldOfferState(), 0);
    }

    /// @inheritdoc ISeavaultYieldOffers
    function maxWstethPerWeth() external view returns (uint128) {
        return _yieldOfferState().maxWstethPerWeth;
    }

    /// @inheritdoc ISeavaultYieldOffers
    function yieldFundingRevision() external view returns (uint64) {
        return _yieldOfferState().revision;
    }

    /// @inheritdoc ISeavaultYieldOffers
    function closedYieldOffers(bytes32 digest) external view returns (bool) {
        return _yieldOfferState().closed[digest];
    }

    /// @inheritdoc ISeavaultYieldOffers
    function yieldOfferDigest(YieldOffer calldata offer) external view returns (bytes32) {
        return _yieldOfferDigest(offer);
    }

    /// @inheritdoc ISeavaultYieldOffers
    function cancelYieldOffer(bytes32 digest) external {
        Seavault vault = Seavault(payable(address(this)));
        if (msg.sender != vault.owner() && msg.sender != vault.keeper()) {
            revert Seavault.NotOwnerOrKeeper(msg.sender);
        }
        _yieldOfferState().closed[digest] = true;
        emit YieldOfferCancelled(digest);
    }

    /// @inheritdoc ContractOffererInterface
    /// @dev Context is `abi.encode(YieldOffer, bytes keeperSignature, Seavault.CollectionWitness[])`.
    ///      The advanced order uses a zero offerer conduit key and quotes one concrete NFT item.
    function generateOrder(
        address,
        SpentItem[] calldata minimumReceived,
        SpentItem[] calldata maximumSpent,
        bytes calldata context
    ) external returns (SpentItem[] memory offer, ReceivedItem[] memory consideration) {
        if (msg.sender != address(seaport)) revert NotSeaport();
        (YieldOffer memory bid, bytes32 digest) =
            _validateYieldOffer(minimumReceived, maximumSpent, context);

        IERC20 payment = IERC20(bid.paymentToken);
        // Only one offer from this vault can use a payment token's temporary allowance in a
        // settlement.
        if (payment.allowance(address(this), msg.sender) != 0) revert UnsettledYieldOffer();
        _yieldOfferState().closed[digest] = true;

        uint256 spent =
            bid.paymentToken == wNative ? _swapWsteth(bid.amount) : _withdrawUsdc(bid.amount);
        payment.forceApprove(msg.sender, bid.amount);

        emit YieldOfferFilled(digest, bid.paymentToken, bid.amount, spent);
        return _yieldOrderItems(minimumReceived[0], maximumSpent[0]);
    }

    /// @inheritdoc ContractOffererInterface
    function ratifyOrder(
        SpentItem[] calldata,
        ReceivedItem[] calldata,
        bytes calldata,
        bytes32[] calldata,
        uint256
    ) external view returns (bytes4) {
        if (msg.sender != address(seaport)) revert NotSeaport();
        if (
            IERC20(wNative).allowance(address(this), msg.sender) != 0
                || (usdcYieldReserveToken != address(0)
                    && IERC20(usdc).allowance(address(this), msg.sender) != 0)
        ) revert UnsettledYieldOffer();
        return this.ratifyOrder.selector;
    }

    /// @inheritdoc ContractOffererInterface
    /// @dev Checks the signed terms and vault policy. The fill itself checks swap liquidity and
    ///      the Aave withdrawal.
    function previewOrder(
        address caller,
        address,
        SpentItem[] calldata minimumReceived,
        SpentItem[] calldata maximumSpent,
        bytes calldata context
    ) external view returns (SpentItem[] memory offer, ReceivedItem[] memory consideration) {
        if (caller != address(seaport)) revert NotSeaport();
        _validateYieldOffer(minimumReceived, maximumSpent, context);
        return _yieldOrderItems(minimumReceived[0], maximumSpent[0]);
    }

    /// @inheritdoc ContractOffererInterface
    function getSeaportMetadata()
        external
        pure
        returns (string memory name, Schema[] memory schemas)
    {
        return ("Seavault", new Schema[](0));
    }

    /// @inheritdoc ContractOffererInterface
    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId
            || interfaceId == type(ContractOffererInterface).interfaceId
            || interfaceId == type(ISeavaultHookModule).interfaceId
            || interfaceId == type(ISeavaultYieldOffers).interfaceId;
    }

    function _validateYieldOffer(
        SpentItem[] calldata minimumReceived,
        SpentItem[] calldata maximumSpent,
        bytes calldata context
    ) private view returns (YieldOffer memory bid, bytes32 digest) {
        if (minimumReceived.length != 1 || maximumSpent.length != 1) {
            revert InvalidYieldOfferItems();
        }
        // The item checks below hold any other payment token to the USDC route.
        bool paysUsdc = minimumReceived[0].token != wNative;
        if (!paysUsdc && _yieldOfferState().maxWstethPerWeth == 0) {
            revert YieldOfferFundingDisabled();
        }
        if (context.length > MAX_YIELD_OFFER_CONTEXT_LENGTH) revert InvalidYieldOfferContext();
        bytes memory signature;
        Seavault.CollectionWitness[] memory witnesses;
        (bid, signature, witnesses) =
            abi.decode(context, (YieldOffer, bytes, Seavault.CollectionWitness[]));

        _validateYieldOfferItems(bid, minimumReceived[0], maximumSpent[0]);
        if (block.timestamp < bid.startTime || block.timestamp >= bid.endTime) {
            revert Seavault.InvalidTimeRange();
        }
        uint256 duration = bid.endTime - bid.startTime;
        Seavault vault = Seavault(payable(address(this)));
        uint256 maxOrderDuration = vault.maxOrderDuration();
        if (duration > maxOrderDuration) {
            revert Seavault.OrderDurationTooLong(maxOrderDuration, duration);
        }

        digest = _yieldOfferDigest(bid);
        if (_yieldOfferState().closed[digest]) revert YieldOfferClosed();
        if (ECDSA.recover(digest, signature) != vault.keeper()) {
            revert Seavault.UnauthorizedSigner();
        }

        bytes32 root = vault.policyRoot();
        if (
            root == bytes32(0) || bid.collection == address(0) || witnesses.length != 1
                || witnesses[0].collection != bid.collection
        ) revert Seavault.InvalidCollectionWitness();
        verifyCollectionWitness(witnesses[0], root, paysUsdc);
        uint256 ceiling = witnesses[0].ceiling;
        if (ceiling == 0) revert Seavault.CollectionNotBiddable(bid.collection);
        if (Math.ceilDiv(bid.amount, bid.quantity) > ceiling) {
            revert Seavault.PriceAboveCeiling(ceiling * bid.quantity, bid.amount);
        }
    }

    function _validateYieldOfferItems(
        YieldOffer memory bid,
        SpentItem calldata payment,
        SpentItem calldata asset
    ) private view {
        if (
            payment.itemType != ItemType.ERC20 || payment.token != bid.paymentToken
                || (payment.token != wNative
                    && (payment.token != usdc || usdcYieldReserveToken == address(0)))
                || payment.identifier != 0 || payment.amount != bid.amount || bid.amount == 0
        ) revert InvalidYieldOfferItems();
        if (
            (bid.itemType != ItemType.ERC721 && bid.itemType != ItemType.ERC1155)
                || asset.itemType != bid.itemType || asset.token != bid.collection
                || (!bid.collectionWide && asset.identifier != bid.identifier)
                || asset.amount != bid.quantity || bid.quantity == 0
                || (bid.itemType == ItemType.ERC721 && bid.quantity != 1)
        ) revert InvalidYieldOfferItems();
    }

    /// @dev Swaps the wstETH reserve for exactly `amount` of WETH within the owner's rate.
    function _swapWsteth(uint256 amount) private returns (uint256 spent) {
        uint256 maxInput = Math.mulDiv(amount, _yieldOfferState().maxWstethPerWeth, 1 ether);
        IERC20 reserve = IERC20(yieldReserveToken);
        reserve.forceApprove(address(yieldSwapRouter), maxInput);
        spent = yieldSwapRouter.exactOutputSingle(
            IV3SwapRouter.ExactOutputSingleParams(
                yieldReserveToken, wNative, YIELD_POOL_FEE, address(this), amount, maxInput, 0
            )
        );
        reserve.forceApprove(address(yieldSwapRouter), 0);
    }

    /// @dev Redeems exactly `amount` of USDC from the vault's Aave deposit. Aave burns as much of
    ///      the vault's aUSDC, rounded up by at most one unit, and reverts when the vault holds less
    ///      or the market cannot pay.
    function _withdrawUsdc(uint256 amount) private returns (uint256 withdrawn) {
        IERC20 token = IERC20(usdc);
        uint256 held = token.balanceOf(address(this));
        aavePool.withdraw(usdc, amount, address(this));
        // What arrived is measured, so USDC the vault already held never covers a shortfall. Aave
        // also reads the maximum amount as the whole balance, which is never what a bid pays.
        withdrawn = token.balanceOf(address(this)) - held;
        if (withdrawn != amount) revert YieldReserveShortfall(amount, withdrawn);
    }

    function _yieldOrderItems(SpentItem calldata payment, SpentItem calldata asset)
        private
        view
        returns (SpentItem[] memory offer, ReceivedItem[] memory consideration)
    {
        offer = new SpentItem[](1);
        offer[0] = payment;
        consideration = new ReceivedItem[](1);
        consideration[0] = ReceivedItem(
            asset.itemType, asset.token, asset.identifier, asset.amount, payable(address(this))
        );
    }

    function _yieldOfferDigest(YieldOffer memory bid) private view returns (bytes32) {
        return MessageHashUtils.toTypedDataHash(
            Seavault(payable(address(this))).seaportDomainSeparator(),
            keccak256(
                abi.encode(
                    YIELD_OFFER_TYPEHASH,
                    address(this),
                    bid,
                    seaport.getCounter(address(this)),
                    _yieldOfferState().revision
                )
            )
        );
    }

    function _setYieldOfferFunding(YieldOfferState storage state, uint128 rate) private {
        state.maxWstethPerWeth = rate;
        ++state.revision;
        emit YieldOfferFundingUpdated(rate, state.revision);
    }

    function _yieldOfferState() private pure returns (YieldOfferState storage state) {
        assembly ("memory-safe") {
            state.slot := YIELD_OFFER_STORAGE_LOCATION
        }
    }
}
