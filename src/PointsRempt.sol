// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract PointRedempt is
    Initializable,
    ReentrancyGuardUpgradeable,
    PausableUpgradeable,
    AccessControlUpgradeable,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;

    // 角色定义
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    // 积分榜结构
    struct LeaderboardEntry {
        address userWallet; // 用户钱包地址
        uint256 score; // 用户积分
    }

    // 状态变量
    uint256 public fundAccount; // 资金账户余额
    uint256 public fundsTobeClaim; // 待领取的总usdt
    address public usdtToken;
    mapping(address => uint256) public userScores; // 用户积分 (任务UUID)
    uint256 totalScores; // 任务总积分 (任务UUID)
    uint256 public claimedScores; // 已用于领取奖励的积分 (任务UUID)

    // 错误定义
    error InvalidAddress();
    error InvalidAmount();
    error InvalidToken();
    error EmptyLeaderboard();
    error TooManyEntries();
    error TransferFailed();
    error Unauthorized();

    // 事件定义
    event UserScoresUpdated(
        address indexed user,
        uint256 indexed scores,
        uint256 timestamp
    );
    event USDTDeposit(
        address indexed depositer,
        uint256 indexed amount,
        uint256 timestamp
    );
    event CompensationDistributed(
        address indexed user,
        uint256 indexed amount,
        uint256 timestamp
    );
    event USDTClaimed(
        address indexed user,
        uint256 indexed amount,
        uint256 timestamp
    );

    // 常量定义
    uint256 public constant MAX_LEADERBOARD_SIZE = 1000; // 最大积分排行榜条目数

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice 初始化合约
     * @param _admin 管理员地址
     * @param _projectOwner 项目方地址
     * @param _usdtToken usdt地址
     */
    function initialize(
        address _admin,
        address _projectOwner,
        address _usdtToken
    ) public initializer {
        if (_admin == address(0)) revert InvalidAddress();
        if (_projectOwner == address(0)) revert InvalidAddress();

        __ReentrancyGuard_init();
        __Pausable_init();
        __AccessControl_init();
        __UUPSUpgradeable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, _admin);
        _grantRole(ADMIN_ROLE, _admin);
        _grantRole(UPGRADER_ROLE, _admin);

        _grantRole(OPERATOR_ROLE, _projectOwner);
        _grantRole(OPERATOR_ROLE, _admin);

        usdtToken = _usdtToken;
    }

    /**
     * @notice 更新用户积分 (仅管理员)
     * @param user 用户地址
     * @param scores 新增积分
  
     */
    function updateUserScores(
        address user,
        uint256 scores
    ) external onlyRole(OPERATOR_ROLE) {
        if (user == address(0)) revert InvalidAddress();
        if (scores == 0) revert InvalidAmount();
        userScores[user] += scores;
        totalScores += scores;

        emit UserScoresUpdated(user, scores, block.timestamp);
    }

    /**
     * @notice 批量更新用户积分 (仅管理员)
     * @param users 用户地址
     * @param scores 新增积分
  
     */
    function batchUpdateUserScores(
        address[] memory users,
        uint256[] memory scores
    ) external onlyRole(OPERATOR_ROLE) {
        if (users.length != scores.length || users.length == 0) {
            revert InvalidAmount();
        }

        for (uint256 i = 0; i < users.length; i++) {
            address user = users[i];
            uint256 score = scores[i];
            if (user == address(0)) revert InvalidAddress();
            if (score == 0) revert InvalidAmount();
            userScores[user] += score;
            totalScores += score;

            emit UserScoresUpdated(user, score, block.timestamp);
        }
    }

    /**
     * @notice 项目方充值USDT到账户
     * @param amount 充值金额
     */
    function depositToAccount(
        uint256 amount
    ) external nonReentrant whenNotPaused {
        if (amount == 0) revert InvalidAmount();

        fundAccount += amount;
        fundsTobeClaim += amount;
        IERC20(usdtToken).safeTransferFrom(msg.sender, address(this), amount);

        emit USDTDeposit(msg.sender, amount, block.timestamp);
    }

    /**
     * @notice 提交积分榜并执行兑换USDT
     * @param leaderboard 积分榜数据
     */
    function compensateByScore(
        LeaderboardEntry[] memory leaderboard
    ) external nonReentrant whenNotPaused onlyRole(OPERATOR_ROLE) {
        if (leaderboard.length == 0) revert EmptyLeaderboard();
        if (leaderboard.length > MAX_LEADERBOARD_SIZE) revert TooManyEntries();

        uint256 totalScore = 0;
        // 先计算总积分，同时验证地址和跳过零积分用户
        for (uint256 i = 0; i < leaderboard.length; i++) {
            if (leaderboard[i].userWallet == address(0)) {
                revert InvalidAddress();
            }
            if (userScores[leaderboard[i].userWallet] == 0) {
                continue; // 跳过没有积分的用户(防止用户提前自行claim)
            }
            totalScore += leaderboard[i].score;
        }

        if (totalScore == 0) revert EmptyLeaderboard();

        // 按积分比例分配保证金，智能处理精度损失
        uint256 distributedAmount = 0;

        for (uint256 i = 0; i < leaderboard.length; i++) {
            if (leaderboard[i].score == 0) continue; // 跳过零积分用户

            uint256 compensation = (fundsTobeClaim * leaderboard[i].score) /
                totalScore;

            if (compensation > 0) {
                _safeTransfer(
                    usdtToken,
                    leaderboard[i].userWallet,
                    compensation
                );
                distributedAmount += compensation;

                emit CompensationDistributed(
                    leaderboard[i].userWallet,
                    compensation,
                    block.timestamp
                );
            }
        }

        // 更新状态
        fundsTobeClaim = 0;
        fundAccount -= distributedAmount;
    }

    /**
     * @notice 用户自行用积分兑换USDT
     * @notice 由用户自己发起领取
     */
    function claimMarginToUser() external nonReentrant whenNotPaused {
        if (userScores[msg.sender] == 0) {
            revert Unauthorized(); // 用户没有积分，不能领取
        }

        uint256 share = (userScores[msg.sender] * fundsTobeClaim) / totalScores;

        fundAccount -= share;
        userScores[msg.sender] == 0; // 清零用户积分
        claimedScores += userScores[msg.sender]; // 记录已领取积分

        // 转账给用户
        _safeTransfer(usdtToken, msg.sender, share);

        if (claimedScores >= totalScores) {
            // 所有积分用户都已领取，更新任务状态
            fundsTobeClaim = 0;
        }

        emit USDTClaimed(msg.sender, share, block.timestamp);
    }

    // 内部函数

    /**
     * @notice 安全转账 (支持原生代币和ERC20)
     */
    function _safeTransfer(address token, address to, uint256 amount) internal {
        if (token == address(0)) {
            // 原生代币转账
            (bool success, ) = to.call{value: amount}("");
            if (!success) revert TransferFailed();
        } else {
            // ERC20转账
            IERC20(token).safeTransfer(to, amount);
        }
    }

    // 管理函数

    /**
     * @notice 暂停合约
     */
    function pause() external onlyRole(ADMIN_ROLE) {
        _pause();
    }

    /**
     * @notice 恢复合约
     */
    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }

    /**
     * @notice 紧急提取 (仅管理员)
     */
    function emergencyWithdraw(
        address token,
        address to,
        uint256 amount
    ) external nonReentrant onlyRole(ADMIN_ROLE) whenPaused {
        if (to == address(0)) revert InvalidAddress();
        if (amount == 0) revert InvalidAmount();
        _safeTransfer(token, to, amount);
    }

    /**
     * @notice 升级授权
     */
    function _authorizeUpgrade(
        address newImplementation
    ) internal override onlyRole(UPGRADER_ROLE) {}

    /**
     * @notice 支持接收原生代币
     */
    receive() external payable {}
}
