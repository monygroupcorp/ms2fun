// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Ownable } from "solady/auth/Ownable.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SmartTransferLib } from "../../libraries/SmartTransferLib.sol";
import { ProtocolTreasuryV1 } from "../../treasury/ProtocolTreasuryV1.sol";

/// @dev The one read the escrow needs from a bonding instance: whether it has graduated.
interface IBondInstance {
    function graduated() external view returns (bool);
}

/**
 * @title DeployBondEscrow
 * @notice Escrow for the refundable anti-spam bond a creator posts when creating an ERC404 instance.
 * @dev Note:
 *      - Refunded to the creator once the instance graduates; forfeited to the treasury (tagged
 *        `BOND_FORFEIT`) if it has not graduated by the bond's deadline; the owner may `release` early.
 *      - A separate non-upgradeable contract, so neither the factory nor the EIP-170-bound instance
 *        holds the ETH. `bondAmount == 0` takes no bond.
 *      - Each bond records its forfeit terms at post, so no later change by either side moves its
 *        deadline.
 */
contract DeployBondEscrow is Ownable, ReentrancyGuard {
    // ── Errors ──────────────────────────────────────────────────────────────
    error InvalidAddress();
    error OnlyFactory();
    error NoBondValue();
    error IncorrectBondValue();
    error BondAlreadyPosted();
    error NoBond();
    error BondAlreadySettled();
    error NotGraduated();
    error AlreadyGraduated();
    error NotYetForfeitable();
    error BondTermsOutOfRange();

    // ── Types ───────────────────────────────────────────────────────────────
    struct Bond {
        address creator; // recorded refund recipient (the instance's `owner` / creator)
        uint256 amount; // escrowed ETH
        uint40 createdAt; // post timestamp; also the sentinel (0 == no bond)
        bool settled; // refunded / forfeited / released — terminal, blocks double-spend
        // The forfeit terms in force at `createdAt`, narrowed so these four fields pack into one slot.
        uint40 maxBondDuration; // seconds, as `maxBondDuration` read at post
        uint32 graceDays; // days, as `graceDays` read at post
    }

    // ── Immutable wiring ──────────────────────────────────────────────────────
    /// @notice The only address allowed to post bonds — the ERC404 factory choke point.
    address public immutable factory;

    /// @notice WETH, used by `refund` and `release` to pay a creator that rejects plain ETH, so a
    ///         rejecting recipient can never strand its bond.
    address public immutable weth;

    // ── Storage ───────────────────────────────────────────────────────────────
    /// @notice Protocol treasury; forfeited bonds are deposited here tagged `BOND_FORFEIT`.
    address public protocolTreasury;

    /// @notice Bond required per create. 0 means no bond is taken. Owner-tuned.
    uint256 public bondAmount;
    /// @notice Grace window (in days) added on top of the forfeit deadline. Owner-tuned; recorded
    ///         onto each bond at post, so a change here governs later bonds only.
    uint256 public graceDays = 30;
    /// @notice How long a bond may sit before it becomes forfeitable. Owner-tuned; recorded onto
    ///         each bond at post, so a change here governs later bonds only.
    uint256 public maxBondDuration = 180 days;

    /// @notice instance => escrowed bond record.
    mapping(address => Bond) public bonds;

    // ── Events ──────────────────────────────────────────────────────────────
    event BondPosted(address indexed instance, address indexed creator, uint256 amount);
    event BondRefunded(address indexed instance, address indexed creator, uint256 amount);
    event BondForfeited(address indexed instance, address indexed creator, uint256 amount);
    event BondReleased(address indexed instance, address indexed creator, uint256 amount);
    event ProtocolTreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event BondAmountUpdated(uint256 newBondAmount);
    event GraceDaysUpdated(uint256 newGraceDays);
    event MaxBondDurationUpdated(uint256 newMaxBondDuration);

    constructor(address _owner, address _factory, address _protocolTreasury, address _weth) {
        if (_owner == address(0) || _factory == address(0) || _protocolTreasury == address(0) || _weth == address(0)) {
            revert InvalidAddress();
        }
        _initializeOwner(_owner);
        factory = _factory;
        protocolTreasury = _protocolTreasury;
        weth = _weth;
    }

    // ── Escrow lifecycle ──────────────────────────────────────────────────────

    /// @notice Escrow `msg.value`, exactly `bondAmount`, as the bond for `instance`, refundable to
    ///         `creator`. Factory-only. Reverts if a bond is already posted. Emits {BondPosted}.
    function postBond(address instance, address creator) external payable {
        if (msg.sender != factory) revert OnlyFactory();
        if (instance == address(0) || creator == address(0)) revert InvalidAddress();
        if (msg.value == 0) revert NoBondValue();
        if (msg.value != bondAmount) revert IncorrectBondValue();
        if (bonds[instance].createdAt != 0) revert BondAlreadyPosted();
        // Refuse rather than truncate: a truncated term would shorten a real deadline.
        if (maxBondDuration > type(uint40).max || graceDays > type(uint32).max) revert BondTermsOutOfRange();

        bonds[instance] = Bond({
            creator: creator,
            amount: msg.value,
            createdAt: uint40(block.timestamp),
            settled: false,
            maxBondDuration: uint40(maxBondDuration),
            graceDays: uint32(graceDays)
        });
        emit BondPosted(instance, creator, msg.value);
    }

    /// @notice Refund a bond once its instance has graduated. Permissionless — anyone can trigger
    ///         the payout, but the ETH always goes to the recorded creator.
    function refund(address instance) external nonReentrant {
        Bond storage b = bonds[instance];
        if (b.createdAt == 0) revert NoBond();
        if (b.settled) revert BondAlreadySettled();
        if (!IBondInstance(instance).graduated()) revert NotGraduated();

        b.settled = true; // effects before interaction — blocks re-entrant double-refund
        uint256 amount = b.amount;
        address creator = b.creator;
        SmartTransferLib.smartTransferETH(creator, amount, weth);
        emit BondRefunded(instance, creator, amount);
    }

    /// @notice Forfeit a bond to the treasury once the deadline has passed without graduation.
    ///         Permissionless. Deadline = `createdAt` plus the `maxBondDuration` and `graceDays`
    ///         recorded on the bond when it was posted.
    /// @dev Note: The instance's creator-settable, unbounded `bondingMaturityTime` is not read; anchoring
    ///      on it would let a creator push the deadline past any protocol cap.
    function forfeit(address instance) external nonReentrant {
        Bond storage b = bonds[instance];
        if (b.createdAt == 0) revert NoBond();
        if (b.settled) revert BondAlreadySettled();
        if (IBondInstance(instance).graduated()) revert AlreadyGraduated();

        uint256 deadline = uint256(b.createdAt) + b.maxBondDuration + uint256(b.graceDays) * 1 days;
        if (block.timestamp <= deadline) revert NotYetForfeitable();

        b.settled = true; // effects before interaction — blocks re-entrant double-forfeit
        uint256 amount = b.amount;
        address creator = b.creator;
        // Tagged deposit, not the plain `receive()` (tagged OTHER), so the treasury books it as a forfeit.
        ProtocolTreasuryV1(payable(protocolTreasury)).deposit{ value: amount }(ProtocolTreasuryV1.Source.BOND_FORFEIT);
        emit BondForfeited(instance, creator, amount);
    }

    /// @notice Return an unsettled bond to its creator ahead of the deadline. Owner-only.
    function release(address instance) external onlyOwner nonReentrant {
        Bond storage b = bonds[instance];
        if (b.createdAt == 0) revert NoBond();
        if (b.settled) revert BondAlreadySettled();

        b.settled = true;
        uint256 amount = b.amount;
        address creator = b.creator;
        SmartTransferLib.smartTransferETH(creator, amount, weth);
        emit BondReleased(instance, creator, amount);
    }

    // ── Owner levers ──────────────────────────────────────────────────────────

    function setProtocolTreasury(address _treasury) external onlyOwner {
        if (_treasury == address(0)) revert InvalidAddress();
        address old = protocolTreasury;
        protocolTreasury = _treasury;
        emit ProtocolTreasuryUpdated(old, _treasury);
    }

    function setBondAmount(uint256 _bondAmount) external onlyOwner {
        bondAmount = _bondAmount;
        emit BondAmountUpdated(_bondAmount);
    }

    function setGraceDays(uint256 _graceDays) external onlyOwner {
        graceDays = _graceDays;
        emit GraceDaysUpdated(_graceDays);
    }

    function setMaxBondDuration(uint256 _maxBondDuration) external onlyOwner {
        maxBondDuration = _maxBondDuration;
        emit MaxBondDurationUpdated(_maxBondDuration);
    }
}
