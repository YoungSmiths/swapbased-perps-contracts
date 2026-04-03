// SPDX-License-Identifier: MIT

pragma solidity 0.6.12;

import "../libraries/math/SafeMath.sol";
import "../libraries/token/IERC20.sol";
import "../libraries/token/SafeERC20.sol";
import "../libraries/utils/ReentrancyGuard.sol";

import "../tokens/interfaces/IUSDB.sol";
import "./interfaces/IVault.sol";
import "./interfaces/IVaultUtils.sol";
import "./interfaces/IVaultPriceFeed.sol";

/// @title Vault — 永续与现货流动性核心合约
/// @notice 本合约是协议的「资金与仓位账本」：托管白名单 ERC20、记账 USDB 在各资产池上的负债、记录每笔聚合永续仓位，并在 `swap` / 铸赎 USDB / 加减仓时按预言机价格更新池子与负债。用户通常不直接调用本合约，而是通过 Router 下单；定价来自 `priceFeed`（如 VaultPriceFeed 聚合预言机 ± AMM）。
/// @dev **整体在做什么（结合实例）**
/// - **铸 USDB**：用户把 1000 USDC 打入 Vault，`buyUSDB` 按「用户卖币」侧低价估值，扣费后增加该池 `poolAmounts` / `usdbAmounts` 并 `mint` USDB 给用户。类比：把抵押品存入金库并借出稳定币。
/// - **现货换仓**：用户用 1 WBTC 换出 ETH，`swap` 对 `_tokenIn` 用低价、对 `_tokenOut` 用高价，使池子少付多收；同时把等价 USDB 负债从 ETH 池挪到 WBTC 池。类比：DEX 池换币，但负债在多资产间迁移。
/// - **做多 ETH**：多头要求 `collateralToken == indexToken`（如都用 WETH）。用户转入 1 ETH 作抵押，`_sizeDelta` 增加名义 10 ETH 的 USD 规模，用 `getMaxPrice(ETH)` 开仓；池子为潜在盈利预留 `reservedAmounts`，并更新 `guaranteedUsd`。
/// - **做空 ETH**：空头用 USDC 等稳定币抵押，`indexToken` 为 WETH；全局 `globalShortSizes` / `globalShortAveragePrices` 跟踪空头总敞口均价。
/// - **平仓 / 清算**：`decreasePosition` 按比例释放预留、结算盈亏与手续费；`liquidatePosition` 在抵押不足或杠杆过高时没收仓位并向 `_feeReceiver` 支付 `liquidationFeeUsd`。
/// @dev **精度约定**：价格多为 `PRICE_PRECISION`（1e30）；杠杆常用「基点」，`10000` = 1x，`500000` = 50x；与具体代币小数位结合时用 `adjustForDecimals` / `tokenDecimals`。
contract Vault is ReentrancyGuard, IVault {
    using SafeMath for uint256;
    using SafeERC20 for IERC20;

    /// @dev 单用户、单抵押品、单指数、单方向下的一条聚合仓位；同一键上多次加仓会合并更新均价与规模。
    /// 例：Alice 用 WETH 做多 WETH，`getPositionKey(Alice,WETH,WETH,true)` 唯一对应一条记录。
    struct Position {
        /// @dev 名义仓位规模（内部 USD 记账刻度，与 `PRICE_PRECISION`、预言机价配合；非「链上 token 个数」）。
        /// 例：约等于「若按 USD 计的合约名义价值」，10x 杠杆下常显著大于 `collateral`。
        uint256 size;
        /// @dev 该仓当前抵押品折算的 USD（扣费后净值方向由后续结算更新）。
        /// 例：存入价值 1000 USD 的 ETH 作抵押，此处为 1e30 精度下的 USD 数值。
        uint256 collateral;
        /// @dev 持仓加权平均价（`PRICE_PRECISION`）。加仓时用 `getNextAveragePrice` 与最新价混合。
        uint256 averagePrice;
        /// @dev 开仓/上次更新时 `cumulativeFundingRates[collateralToken]` 的快照，用于算资金费。
        uint256 entryFundingRate;
        /// @dev 为兑付该仓潜在盈利而在池内锁定的抵押代币数量（与全池 `reservedAmounts` 同步增减）。
        uint256 reserveAmount;
        /// @dev 累计已实现盈亏（减仓时按 `UpdatePnl` 累加）。
        int256 realisedPnl;
        /// @dev 最近一次加仓时间戳；`getDelta` 在 `minProfitTime` 内可能要求最小盈利比例。
        uint256 lastIncreasedTime;
    }

    /// @dev 万分比基数（10000 = 100%）
    uint256 public constant BASIS_POINTS_DIVISOR = 10000;
    /// @dev 资金费率累加精度
    uint256 public constant FUNDING_RATE_PRECISION = 1000000;
    /// @dev 价格统一精度（与预言机/内部计价一致）
    uint256 public constant PRICE_PRECISION = 10**30;
    /// @dev 最小杠杆倍数（10000 = 1x）
    uint256 public constant MIN_LEVERAGE = 10000; // 1x
    /// @dev USDB 小数位
    uint256 public constant USDB_DECIMALS = 18;
    /// @dev 各类费率上限（基点，500 = 5%）
    uint256 public constant MAX_FEE_BASIS_POINTS = 500; // 5%
    /// @dev 清算费上限（USD 计价精度同 PRICE_PRECISION）
    uint256 public constant MAX_LIQUIDATION_FEE_USD = 100 * PRICE_PRECISION; // 100 USD
    /// @dev 资金费率更新最小间隔
    uint256 public constant MIN_FUNDING_RATE_INTERVAL = 1 hours;
    /// @dev 资金费率因子上限（10000 = 1%）
    uint256 public constant MAX_FUNDING_RATE_FACTOR = 10000; // 1%

    /// @dev 是否已完成 `initialize`（仅能初始化一次）
    bool public override isInitialized;
    /// @dev 是否允许池内资产互换
    bool public override isSwapEnabled = true;
    /// @dev 是否允许开仓/加仓杠杆
    bool public override isLeverageEnabled = true;

    /// @dev 外部工具合约：清算校验、费率、资金费钩子等均委托至此
    IVaultUtils public vaultUtils;

    /// @dev 可调用 `setError` 写入错误文案的合约地址
    address public errorController;

    /// @dev 主路由合约；另见 `approvedRouters`
    address public override router;
    /// @dev 价格预言机（VaultPriceFeed）
    address public override priceFeed;

    /// @dev USDB 代币地址
    address public override usdb;
    /// @dev 治理地址（可改参数、提费等）
    address public override gov;

    /// @dev 已列入白名单的代币种类数
    uint256 public override whitelistedTokenCount;

    /// @dev 允许的最大杠杆（基点制：`杠杆倍数 * 10000`）。例：`500000` 表示最大 50 倍。
    uint256 public override maxLeverage = 50 * 10000; // 50x

    /// @dev 单次清算向清算人支付的 USD 费用（精度同 `PRICE_PRECISION`）。例：`5 * 1e30` 表示约 5 USD 奖励。
    uint256 public override liquidationFeeUsd;
    /// @dev 非稳定币相关税负基点（`50` = 0.5%，分母 `BASIS_POINTS_DIVISOR`）。用于动态费模型等。
    uint256 public override taxBasisPoints = 50; // 0.5%
    /// @dev 稳定币相关税负基点
    uint256 public override stableTaxBasisPoints = 20; // 0.2%
    /// @dev 铸造/销毁 USDB 费率基点
    uint256 public override mintBurnFeeBasisPoints = 30; // 0.3%
    /// @dev 普通互换费率基点
    uint256 public override swapFeeBasisPoints = 30; // 0.3%
    /// @dev 稳定币对互换费率基点
    uint256 public override stableSwapFeeBasisPoints = 4; // 0.04%
    /// @dev 仓位（保证金）相关费率基点
    uint256 public override marginFeeBasisPoints = 10; // 0.1%

    /// @dev 加仓后需持有多久才取消「最小盈利」门槛（秒）
    uint256 public override minProfitTime;
    /// @dev 是否启用动态费率（由 VaultUtils 等配合）
    bool public override hasDynamicFees = false;

    /// @dev 资金费结算周期间隔
    uint256 public override fundingInterval = 8 hours;
    /// @dev 非稳定币抵押池的资金费率因子
    uint256 public override fundingRateFactor;
    /// @dev 稳定币抵押池的资金费率因子
    uint256 public override stableFundingRateFactor;
    /// @dev 所有白名单代币权重之和（用于指数目标负债分配）
    uint256 public override totalTokenWeights;

    /// @dev 取价时是否并入 AMM 价格
    bool public includeAmmPrice = true;
    /// @dev 当前是否处于 swap 定价路径（影响预言机分支）
    bool public useSwapPricing = false;

    /// @dev 为 true 时仅 `isManager` 可执行买/卖 USDB 等管理操作
    bool public override inManagerMode = false;
    /// @dev 为 true 时仅 `isLiquidator` 可清算
    bool public override inPrivateLiquidationMode = false;

    /// @dev 允许交易的最高 gasPrice（0 表示不限制），用于抑制抢跑
    uint256 public override maxGasPrice;

    /// @dev 用户 -> 路由 -> 是否授权：非 router 代操时需用户预先批准
    mapping(address => mapping(address => bool)) public override approvedRouters;
    /// @dev 私有清算模式下的清算人白名单
    mapping(address => bool) public override isLiquidator;
    /// @dev Manager 模式下的管理员白名单
    mapping(address => bool) public override isManager;

    /// @dev 全部白名单代币列表（顺序无关）
    address[] public override allWhitelistedTokens;

    /// @dev 代币是否已白名单
    mapping(address => bool) public override whitelistedTokens;
    /// @dev 各代币链上 decimals
    mapping(address => uint256) public override tokenDecimals;
    /// @dev 各指数代币最小盈利基点（防短线 front-run）
    mapping(address => uint256) public override minProfitBasisPoints;
    /// @dev 是否为稳定币（抵押/计价逻辑不同）
    mapping(address => bool) public override stableTokens;
    /// @dev 指数代币是否允许做空
    mapping(address => bool) public override shortableTokens;

    /// @dev 合约内各代币余额缓存，仅用于计算 `_transferIn` 的增量
    mapping(address => uint256) public override tokenBalances;

    /// @dev 指数成分权重：与 USDB 总供应共同决定各池「目标 USDB 负债」
    mapping(address => uint256) public override tokenWeights;

    /// @dev 各白名单代币池对应的 USDB 负债记账（多资产可铸 USDB，分项记录）
    mapping(address => uint256) public override usdbAmounts;

    /// @dev 单池 USDB 负债上限（0 表示不限制）
    mapping(address => uint256) public override maxUsdbAmounts;

    /// @dev 可用于杠杆与流动性的池内代币数量（不含仅作账本意义的部分；与 `tokenBalances` 区分）
    mapping(address => uint256) public override poolAmounts;

    /// @dev 为未平仓杠杆预留、需从 pool 中锁定的代币量
    mapping(address => uint256) public override reservedAmounts;

    /// @dev 从可 swap 流动性中预留的缓冲量，保证杠杆侧有足够深度
    mapping(address => uint256) public override bufferAmounts;

    /// @dev 多头仓位隐含的「担保 USD」：用于赎回 USDB 时的抵押估值与 `guaranteedUsd` 逻辑
    mapping(address => uint256) public override guaranteedUsd;

    /// @dev 各抵押代币累计资金费率（利用率越高、间隔越长则累加越多）
    mapping(address => uint256) public override cumulativeFundingRates;
    /// @dev 各代币上次对齐到 `fundingInterval` 的资金费更新时间
    mapping(address => uint256) public override lastFundingTimes;

    /// @dev 全部未平仓聚合仓位
    mapping(bytes32 => Position) public positions;

    /// @dev 各代币累计待提取的手续费（代币数量）
    mapping(address => uint256) public override feeReserves;

    /// @dev 各指数代币全局空头名义规模
    mapping(address => uint256) public override globalShortSizes;
    /// @dev 各指数代币全局空头加权均价
    mapping(address => uint256) public override globalShortAveragePrices;
    /// @dev 各指数代币全局空头规模上限（0 不限制）
    mapping(address => uint256) public override maxGlobalShortSizes;

    /// @dev 错误码 -> 可读错误信息（配合 `errorController`）
    mapping(uint256 => string) public errors;

    /// @notice 用代币买入并铸造 USDB
    /// @dev `account` 为接收 USDB 的地址；`tokenAmount` 为转入抵押代币数量；`usdbAmount` 为实际铸造量；`feeBasisPoints` 为本次费率（如 30 表示 0.3%）。
    /// 例：向池子转入 1000 USDC，扣除费率后铸出约 997 USDB 到 `account`。
    event BuyUSDB(address account, address token, uint256 tokenAmount, uint256 usdbAmount, uint256 feeBasisPoints);
    /// @notice 销毁 USDB 并按池子规则赎回指定代币
    /// @dev `usdbAmount` 为销毁的 USDB；`tokenAmount` 为扣费后转给用户的代币数量。
    /// 例：销毁 100 USDB，从 USDC 池取出约 99.x USDC（视费率与价格）。
    event SellUSDB(address account, address token, uint256 usdbAmount, uint256 tokenAmount, uint256 feeBasisPoints);
    /// @notice 池内两白名单资产互换（完整字段版）
    /// @dev `amountOut` 为扣费前理论输出；`amountOutAfterFees` 为实际转出；`feeBasisPoints` 为本次 swap 费率。
    /// 例：用 10 ETH 换出约 30 WBTC（数字仅示意），事件里记录进出数量与费率。
    event Swap(address account, address tokenIn, address tokenOut, uint256 amountIn, uint256 amountOut, uint256 amountOutAfterFees, uint256 feeBasisPoints);
    /// @notice 旧版兼容：第二版 Swap，便于按 `tokenIn`/`tokenOut` 索引检索
    event Swap(bytes32 indexed account, address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut);

    /// @notice 杠杆加仓：抵押转入、名义规模增加、手续费与资金费结算
    /// @dev `key` 为 `getPositionKey`；`collateralDelta` 为本次抵押的 USD 价值增量；`sizeDelta` 为名义增量；`price` 为本次成交价侧；`fee` 为本次扣除的 USD 费用。
    /// 例：在已有仓位上再押 500 USD 并增加 5000 USD 名义，`sizeDelta` 对应后者。
    event IncreasePosition(
        bytes32 key,
        address account,
        address collateralToken,
        address indexToken,
        uint256 collateralDelta,
        uint256 sizeDelta,
        bool isLong,
        uint256 price,
        uint256 fee
    );
    /// @notice 减仓：减少名义与/或提取抵押
    /// @dev `collateralDelta`/`sizeDelta` 为本次请求减少的抵押与名义；`fee` 为本次结算相关费用（USD）。
    event DecreasePosition(
        bytes32 key,
        address account,
        address collateralToken,
        address indexToken,
        uint256 collateralDelta,
        uint256 sizeDelta,
        bool isLong,
        uint256 price,
        uint256 fee
    );
    /// @notice 清算：仓位被强制关闭（非状态 2 的减仓全平）
    /// @dev `markPrice` 为用于记录的标记价；`realisedPnl` 为仓位内累计已实现值快照。
    event LiquidatePosition(
        bytes32 key,
        address account,
        address collateralToken,
        address indexToken,
        bool isLong,
        uint256 size,
        uint256 collateral,
        uint256 reserveAmount,
        int256 realisedPnl,
        uint256 markPrice
    );
    /// @notice 仓位字段在部分平仓后更新
    event UpdatePosition(
        bytes32 key,
        uint256 size,
        uint256 collateral,
        uint256 averagePrice,
        uint256 entryFundingRate,
        uint256 reserveAmount,
        int256 realisedPnl,
        uint256 markPrice
    );
    /// @notice 完全平仓：即将 `delete positions[key]` 前的最终快照
    event ClosePosition(bytes32 key, uint256 size, uint256 collateral, uint256 averagePrice, uint256 entryFundingRate, uint256 reserveAmount, int256 realisedPnl);

    /// @notice 抵押代币累计资金费率滚动更新（`cumulativeFundingRates[token]` 新值）
    /// @dev 例：每 8 小时结算一次，事件中的 `fundingRate` 为更新后的累计值（具体语义以 VaultUtils/实现为准）。
    event UpdateFundingRate(address token, uint256 fundingRate);
    /// @notice `_reduceCollateral` 内对某档盈亏记账
    /// @dev `delta` 为按减仓比例分摊的名义盈亏（USD 刻度）。
    event UpdatePnl(bytes32 key, bool hasProfit, uint256 delta);

    /// @notice 互换类费用进入 `feeReserves`
    /// @dev `feeUsd` 为费用美元估值；`feeTokens` 为实际增加的代币数量。
    event CollectSwapFees(address token, uint256 feeUsd, uint256 feeTokens);
    /// @notice 仓位费 + 资金费合并记入 `feeReserves`
    event CollectMarginFees(address token, uint256 feeUsd, uint256 feeTokens);

    /// @notice 仅增加池子深度、不铸 USDB（如协议激励注资）
    event DirectPoolDeposit(address token, uint256 amount);
    /// @notice `poolAmounts[token]` 增加（可用于 swap/杠杆的流动性）
    event IncreasePoolAmount(address token, uint256 amount);
    /// @notice `poolAmounts[token]` 减少
    event DecreasePoolAmount(address token, uint256 amount);
    /// @notice 该资产池对应的 USDB 负债增加
    event IncreaseUsdbAmount(address token, uint256 amount);
    /// @notice 该资产池对应的 USDB 负债减少
    event DecreaseUsdbAmount(address token, uint256 amount);
    /// @notice 为未平仓预留的抵押增加（与杠杆占用相关）
    event IncreaseReservedAmount(address token, uint256 amount);
    /// @notice 预留释放（减仓或清算）
    event DecreaseReservedAmount(address token, uint256 amount);
    /// @notice 多头「担保 USD」增加，影响卖 USDB 赎回时的抵押估值
    event IncreaseGuaranteedUsd(address token, uint256 amount);
    /// @notice 多头「担保 USD」减少
    event DecreaseGuaranteedUsd(address token, uint256 amount);

    /// @dev 部署时设 `gov`；参数稳定后应将 `gov` 迁到 timelock/治理合约
    constructor() public {
        gov = msg.sender;
    }

    /// @notice 一次性初始化核心地址与资金费率参数（仅治理、仅可调用一次）
    /// @param _router 主 Router 合约地址，用户加减仓多经由此合约调用 Vault
    /// @param _usdb USDB 代币合约（可 `mint`/`burn`）
    /// @param _priceFeed VaultPriceFeed 等预言机封装地址
    /// @param _liquidationFeeUsd 每次清算付给清算人的奖励，USD 计价（精度同 `PRICE_PRECISION`，例：5 USD = 5 * 1e30）
    /// @param _fundingRateFactor 非稳定币池资金费系数（与利用率、`fundingInterval` 共同决定费率）
    /// @param _stableFundingRateFactor 稳定币抵押池资金费系数
    function initialize(
        address _router,
        address _usdb,
        address _priceFeed,
        uint256 _liquidationFeeUsd,
        uint256 _fundingRateFactor,
        uint256 _stableFundingRateFactor
    ) external {
        _onlyGov();
        _validate(!isInitialized, 1);
        isInitialized = true;

        router = _router;
        usdb = _usdb;
        priceFeed = _priceFeed;
        liquidationFeeUsd = _liquidationFeeUsd;
        fundingRateFactor = _fundingRateFactor;
        stableFundingRateFactor = _stableFundingRateFactor;
    }

    /// @notice 设置 VaultUtils 实现（清算与费率逻辑）
    function setVaultUtils(IVaultUtils _vaultUtils) external override {
        _onlyGov();
        vaultUtils = _vaultUtils;
    }

    /// @notice 设置可写入 `errors` 映射的控制器地址
    function setErrorController(address _errorController) external {
        _onlyGov();
        errorController = _errorController;
    }

    /// @notice 按错误码设置 require 回退文案（须由 `errorController` 调用）
    function setError(uint256 _errorCode, string calldata _error) external override {
        require(msg.sender == errorController, "Vault: invalid errorController");
        errors[_errorCode] = _error;
    }

    /// @notice 白名单代币数组长度
    function allWhitelistedTokensLength() external view override returns (uint256) {
        return allWhitelistedTokens.length;
    }

    /// @notice 开关 Manager 模式（影响 buyUSDB/sellUSDB 等）
    function setInManagerMode(bool _inManagerMode) external override {
        _onlyGov();
        inManagerMode = _inManagerMode;
    }

    /// @notice 设置某地址是否为 Manager
    function setManager(address _manager, bool _isManager) external override {
        _onlyGov();
        isManager[_manager] = _isManager;
    }

    /// @notice 开关私有清算模式（仅 `isLiquidator` 可清算）
    function setInPrivateLiquidationMode(bool _inPrivateLiquidationMode) external override {
        _onlyGov();
        inPrivateLiquidationMode = _inPrivateLiquidationMode;
    }

    /// @notice 设置清算人白名单
    function setLiquidator(address _liquidator, bool _isActive) external override {
        _onlyGov();
        isLiquidator[_liquidator] = _isActive;
    }

    /// @notice 是否允许 `swap`
    function setIsSwapEnabled(bool _isSwapEnabled) external override {
        _onlyGov();
        isSwapEnabled = _isSwapEnabled;
    }

    /// @notice 是否允许 `increasePosition` 等杠杆操作
    function setIsLeverageEnabled(bool _isLeverageEnabled) external override {
        _onlyGov();
        isLeverageEnabled = _isLeverageEnabled;
    }

    /// @notice 设置交易允许的最大 gas 价格（0 为不限制）
    function setMaxGasPrice(uint256 _maxGasPrice) external override {
        _onlyGov();
        maxGasPrice = _maxGasPrice;
    }

    /// @notice 迁移治理地址
    function setGov(address _gov) external {
        _onlyGov();
        gov = _gov;
    }

    /// @notice 更新价格预言机合约
    function setPriceFeed(address _priceFeed) external override {
        _onlyGov();
        priceFeed = _priceFeed;
    }

    /// @notice 设置系统允许的最大杠杆倍数
    function setMaxLeverage(uint256 _maxLeverage) external override {
        _onlyGov();
        _validate(_maxLeverage > MIN_LEVERAGE, 2);
        maxLeverage = _maxLeverage;
    }

    /// @notice 设置某代币 swap 后池子须保留的最小缓冲（防流动性耗尽）
    function setBufferAmount(address _token, uint256 _amount) external override {
        _onlyGov();
        bufferAmounts[_token] = _amount;
    }

    /// @notice 设置某指数代币全局空头名义上限
    function setMaxGlobalShortSize(address _token, uint256 _amount) external override {
        _onlyGov();
        maxGlobalShortSizes[_token] = _amount;
    }

    /// @notice 批量设置各类费率、清算费与最小盈利时间等
    /// @param _minProfitTime 例：`3600` 表示加仓后 1 小时内若有浮盈但幅度小于 `minProfitBasisPoints` 则不计盈利
    /// @param _hasDynamicFees 是否启用 VaultUtils 侧动态费率
    function setFees(
        uint256 _taxBasisPoints,
        uint256 _stableTaxBasisPoints,
        uint256 _mintBurnFeeBasisPoints,
        uint256 _swapFeeBasisPoints,
        uint256 _stableSwapFeeBasisPoints,
        uint256 _marginFeeBasisPoints,
        uint256 _liquidationFeeUsd,
        uint256 _minProfitTime,
        bool _hasDynamicFees
    ) external override {
        _onlyGov();
        _validate(_taxBasisPoints <= MAX_FEE_BASIS_POINTS, 3);
        _validate(_stableTaxBasisPoints <= MAX_FEE_BASIS_POINTS, 4);
        _validate(_mintBurnFeeBasisPoints <= MAX_FEE_BASIS_POINTS, 5);
        _validate(_swapFeeBasisPoints <= MAX_FEE_BASIS_POINTS, 6);
        _validate(_stableSwapFeeBasisPoints <= MAX_FEE_BASIS_POINTS, 7);
        _validate(_marginFeeBasisPoints <= MAX_FEE_BASIS_POINTS, 8);
        _validate(_liquidationFeeUsd <= MAX_LIQUIDATION_FEE_USD, 9);
        taxBasisPoints = _taxBasisPoints;
        stableTaxBasisPoints = _stableTaxBasisPoints;
        mintBurnFeeBasisPoints = _mintBurnFeeBasisPoints;
        swapFeeBasisPoints = _swapFeeBasisPoints;
        stableSwapFeeBasisPoints = _stableSwapFeeBasisPoints;
        marginFeeBasisPoints = _marginFeeBasisPoints;
        liquidationFeeUsd = _liquidationFeeUsd;
        minProfitTime = _minProfitTime;
        hasDynamicFees = _hasDynamicFees;
    }

    /// @notice 设置资金费结算间隔与多空池因子
    function setFundingRate(
        uint256 _fundingInterval,
        uint256 _fundingRateFactor,
        uint256 _stableFundingRateFactor
    ) external override {
        _onlyGov();
        _validate(_fundingInterval >= MIN_FUNDING_RATE_INTERVAL, 10);
        _validate(_fundingRateFactor <= MAX_FUNDING_RATE_FACTOR, 11);
        _validate(_stableFundingRateFactor <= MAX_FUNDING_RATE_FACTOR, 12);
        fundingInterval = _fundingInterval;
        fundingRateFactor = _fundingRateFactor;
        stableFundingRateFactor = _stableFundingRateFactor;
    }

    /// @notice 添加或更新白名单代币的精度、权重、负债上限与稳定/可做空标记
    /// @param _tokenDecimals 链上 ERC20 `decimals`，例：USDC 为 6
    /// @param _tokenWeight 指数权重；与 `totalTokenWeights` 一起决定 `getTargetUsdbAmount` 目标负债占比
    /// @param _minProfitBps 该标的「最小盈利」万分比；例：`10` 表示浮盈小于名义的 0.1% 可视为 0
    /// @param _maxUsdbAmount 该池允许的最大 USDB 负债；`0` 表示不限制
    /// @param _isStable 是否为稳定币抵押品（空头抵押须为 true）
    /// @param _isShortable 是否允许作为空头指数标的
    function setTokenConfig(
        address _token,
        uint256 _tokenDecimals,
        uint256 _tokenWeight,
        uint256 _minProfitBps,
        uint256 _maxUsdbAmount,
        bool _isStable,
        bool _isShortable
    ) external override {
        _onlyGov();
        // increment token count for the first time
        // 首次入白名单：计数 +1 并加入枚举数组
        if (!whitelistedTokens[_token]) {
            whitelistedTokenCount = whitelistedTokenCount.add(1);
            allWhitelistedTokens.push(_token);
        }

        uint256 _totalTokenWeights = totalTokenWeights;
        _totalTokenWeights = _totalTokenWeights.sub(tokenWeights[_token]);

        whitelistedTokens[_token] = true;
        tokenDecimals[_token] = _tokenDecimals;
        tokenWeights[_token] = _tokenWeight;
        minProfitBasisPoints[_token] = _minProfitBps;
        maxUsdbAmounts[_token] = _maxUsdbAmount;
        stableTokens[_token] = _isStable;
        shortableTokens[_token] = _isShortable;

        totalTokenWeights = _totalTokenWeights.add(_tokenWeight);

        // 校验预言机对该代币可报价
        getMaxPrice(_token);
    }

    /// @notice 将代币移出白名单并清除本地配置（须为已白名单代币）
    function clearTokenConfig(address _token) external {
        _onlyGov();
        _validate(whitelistedTokens[_token], 13);
        totalTokenWeights = totalTokenWeights.sub(tokenWeights[_token]);
        delete whitelistedTokens[_token];
        delete tokenDecimals[_token];
        delete tokenWeights[_token];
        delete minProfitBasisPoints[_token];
        delete maxUsdbAmounts[_token];
        delete stableTokens[_token];
        delete shortableTokens[_token];
        whitelistedTokenCount = whitelistedTokenCount.sub(1);
    }

    /// @notice 治理提取某代币累计的 `feeReserves`
    /// @param _receiver 接收手续费代币的地址（如多签或国库）
    /// @return 实际转出数量，若为 0 表示该池无累计费用
    function withdrawFees(address _token, address _receiver) external override returns (uint256) {
        _onlyGov();
        uint256 amount = feeReserves[_token];
        if (amount == 0) {
            return 0;
        }
        feeReserves[_token] = 0;
        _transferOut(_token, amount, _receiver);
        return amount;
    }

    /// @notice 用户授权某路由可代自己调用 Vault（配合 `approvedRouters`）
    /// @param _router 例：GmxRouter 地址；授权后 `approvedRouters[msg.sender][_router]=true`
    function addRouter(address _router) external {
        approvedRouters[msg.sender][_router] = true;
    }

    /// @notice 撤销对某路由的授权
    function removeRouter(address _router) external {
        approvedRouters[msg.sender][_router] = false;
    }

    /// @notice 治理手动对齐某池 `usdbAmounts`（会计调整，慎用）
    /// @param _amount 目标负债值；若大于当前则增加、小于则减少
    function setUsdbAmount(address _token, uint256 _amount) external override {
        _onlyGov();

        uint256 usdbAmount = usdbAmounts[_token];
        if (_amount > usdbAmount) {
            _increaseUsdbAmount(_token, _amount.sub(usdbAmount));
            return;
        }

        _decreaseUsdbAmount(_token, usdbAmount.sub(_amount));
    }

    /// @notice 将某代币余额迁移至新 Vault（升级迁移用，治理应带 timelock）
    /// @param _newVault 新 Vault 合约地址
    /// @param _amount 转出数量；例：迁移前需确保会计与池子状态已由治理处理完毕
    function upgradeVault(
        address _newVault,
        address _token,
        uint256 _amount
    ) external {
        _onlyGov();
        IERC20(_token).safeTransfer(_newVault, _amount);
    }

    /// @notice 仅增加 `poolAmounts`，不铸 USDB，用于提高池子超额抵押程度
    /// @param _token 白名单代币；例：DAO 向 ETH 池捐赠 100 ETH 加深流动性但不借出 USDB
    function directPoolDeposit(address _token) external override nonReentrant {
        _validate(whitelistedTokens[_token], 14);
        uint256 tokenAmount = _transferIn(_token);
        _validate(tokenAmount > 0, 15);
        _increasePoolAmount(_token, tokenAmount);
        emit DirectPoolDeposit(_token, tokenAmount);
    }

    /// @notice 用白名单代币按预言机价「买入」并铸造 USDB；增加该代币池子规模与 `usdbAmounts` 负债记账
    /// @dev 需 `inManagerMode` 时由 `isManager` 调用；用户须先 `approve` 本合约再 `transferFrom`。
    /// @param _token 抵押的代币地址（须白名单），例：USDC
    /// @param _receiver 接收新铸 USDB 的地址
    /// @return 实际铸造的 USDB 数量（18 位小数）
    function buyUSDB(address _token, address _receiver) external override nonReentrant returns (uint256) {
        _validateManager();
        _validate(whitelistedTokens[_token], 16);
        useSwapPricing = true; // 走 swap 定价分支，与纯杠杆路径区分

        uint256 tokenAmount = _transferIn(_token);
        _validate(tokenAmount > 0, 17);

        updateCumulativeFundingRate(_token, _token);

        // 用户「卖」代币给池子，取对用户不利的低价，等价 USDB 记负债
        uint256 price = getMinPrice(_token);

        uint256 usdbAmount = tokenAmount.mul(price).div(PRICE_PRECISION);
        usdbAmount = adjustForDecimals(usdbAmount, _token, usdb);
        _validate(usdbAmount > 0, 18);

        uint256 feeBasisPoints = vaultUtils.getBuyUsdbFeeBasisPoints(_token, usdbAmount);
        uint256 amountAfterFees = _collectSwapFees(_token, tokenAmount, feeBasisPoints);
        // 税后实际进入池子的代币对应铸 USDB 数量
        uint256 mintAmount = amountAfterFees.mul(price).div(PRICE_PRECISION);
        mintAmount = adjustForDecimals(mintAmount, _token, usdb);

        _increaseUsdbAmount(_token, mintAmount);
        _increasePoolAmount(_token, amountAfterFees);

        IUSDB(usdb).mint(_receiver, mintAmount);

        emit BuyUSDB(_receiver, _token, tokenAmount, mintAmount, feeBasisPoints);

        useSwapPricing = false;
        return mintAmount;
    }

    /// @notice 销毁 USDB 并按赎回逻辑从池子取出对应代币（卖出 USDB）
    /// @param _token 希望换出的资产（须白名单），例：从 USDC 池赎回
    /// @param _receiver 接收代币的地址
    /// @return 扣费后转出的代币数量（该代币自身 decimals）
    function sellUSDB(address _token, address _receiver) external override nonReentrant returns (uint256) {
        _validateManager();
        _validate(whitelistedTokens[_token], 19);
        useSwapPricing = true;

        uint256 usdbAmount = _transferIn(usdb);
        _validate(usdbAmount > 0, 20);

        updateCumulativeFundingRate(_token, _token);

        uint256 redemptionAmount = getRedemptionAmount(_token, usdbAmount);
        _validate(redemptionAmount > 0, 21);

        _decreaseUsdbAmount(_token, usdbAmount);
        _decreasePoolAmount(_token, redemptionAmount);

        IUSDB(usdb).burn(address(this), usdbAmount);

        // `_transferIn` 会增大 `tokenBalances[usdb]`；通常减少余额靠 `_transferOut` 同步
        // USDB 在此处销毁而非转出，需手动 `_updateTokenBalance` 对齐账面
        _updateTokenBalance(usdb);

        uint256 feeBasisPoints = vaultUtils.getSellUsdbFeeBasisPoints(_token, usdbAmount);
        uint256 amountOut = _collectSwapFees(_token, redemptionAmount, feeBasisPoints);
        _validate(amountOut > 0, 22);

        _transferOut(_token, amountOut, _receiver);

        emit SellUSDB(_receiver, _token, usdbAmount, amountOut, feeBasisPoints);

        useSwapPricing = false;
        return amountOut;
    }

    /// @notice 在白名单资产间互换；`getMinPrice`/`getMaxPrice` 对用户取不利侧，并同步 `usdbAmounts` 与池子
    /// @dev 例：`_tokenIn=ETH`、`_tokenOut=USDC`，用户先转入 ETH，合约按价算出 USDC 再扣费转出。
    /// @param _tokenIn 用户转入的资产
    /// @param _tokenOut 用户换出的资产
    /// @param _receiver 接收 `_tokenOut` 的地址
    /// @return 扣费后实际转出的 `_tokenOut` 数量
    function swap(
        address _tokenIn,
        address _tokenOut,
        address _receiver
    ) external override nonReentrant returns (uint256) {
        _validate(isSwapEnabled, 23);
        _validate(whitelistedTokens[_tokenIn], 24);
        _validate(whitelistedTokens[_tokenOut], 25);
        _validate(_tokenIn != _tokenOut, 26);

        useSwapPricing = true;

        updateCumulativeFundingRate(_tokenIn, _tokenIn);
        updateCumulativeFundingRate(_tokenOut, _tokenOut);

        uint256 amountIn = _transferIn(_tokenIn);
        _validate(amountIn > 0, 27);

        uint256 priceIn = getMinPrice(_tokenIn);
        uint256 priceOut = getMaxPrice(_tokenOut);

        uint256 amountOut = amountIn.mul(priceIn).div(priceOut);
        amountOut = adjustForDecimals(amountOut, _tokenIn, _tokenOut);

        // 负债在两种资产间转移：按等价 USDB 金额同时增减两侧 `usdbAmounts`
        uint256 usdbAmount = amountIn.mul(priceIn).div(PRICE_PRECISION);
        usdbAmount = adjustForDecimals(usdbAmount, _tokenIn, usdb);

        uint256 feeBasisPoints = vaultUtils.getSwapFeeBasisPoints(_tokenIn, _tokenOut, usdbAmount);
        uint256 amountOutAfterFees = _collectSwapFees(_tokenOut, amountOut, feeBasisPoints);

        _increaseUsdbAmount(_tokenIn, usdbAmount);
        _decreaseUsdbAmount(_tokenOut, usdbAmount);

        _increasePoolAmount(_tokenIn, amountIn);
        _decreasePoolAmount(_tokenOut, amountOut);

        _validateBufferAmount(_tokenOut);

        _transferOut(_tokenOut, amountOutAfterFees, _receiver);

        emit Swap(_receiver, _tokenIn, _tokenOut, amountIn, amountOut, amountOutAfterFees, feeBasisPoints);
        /// backwards-compatible
        emit Swap( bytes32(uint256(uint160(_receiver))), _tokenIn, _tokenOut, amountIn, amountOutAfterFees);

        useSwapPricing = false;
        return amountOutAfterFees;
    }

    /// @notice 增加杠杆仓位：转入抵押、收取手续费与资金费、更新均价与 `reservedAmounts`；多头增加 `guaranteedUsd`
    /// @dev 须由 `router`、或用户本人、或 `approvedRouters[user][msg.sender]` 调用；多头时 `_collateralToken == _indexToken` 且非稳定币。
    /// @param _account 仓位归属账户（常与 `msg.sender` 或 Router 代操对象一致）
    /// @param _collateralToken 抵押代币（多头与指数同币；空头为稳定币）
    /// @param _indexToken 指数标的（多头：与抵押同；空头：被做空的非稳定币）
    /// @param _sizeDelta 本次增加的名义规模（USD 内部刻度）；例：在原有 5000 名义上再加 2000，则传 2000 对应刻度值
    /// @param _isLong true=做多，false=做空
    function increasePosition(
        address _account,
        address _collateralToken,
        address _indexToken,
        uint256 _sizeDelta,
        bool _isLong
    ) external override nonReentrant {
        _validate(isLeverageEnabled, 28);
        _validateGasPrice();
        _validateRouter(_account);
        _validateTokens(_collateralToken, _indexToken, _isLong);
        vaultUtils.validateIncreasePosition(_account, _collateralToken, _indexToken, _sizeDelta, _isLong);

        updateCumulativeFundingRate(_collateralToken, _indexToken);

        bytes32 key = getPositionKey(_account, _collateralToken, _indexToken, _isLong);
        Position storage position = positions[key];

        uint256 price = _isLong ? getMaxPrice(_indexToken) : getMinPrice(_indexToken);

        if (position.size == 0) {
            position.averagePrice = price;
        }

        if (position.size > 0 && _sizeDelta > 0) {
            position.averagePrice = getNextAveragePrice(_indexToken, position.size, position.averagePrice, _isLong, price, _sizeDelta, position.lastIncreasedTime);
        }

        uint256 fee = _collectMarginFees(_account, _collateralToken, _indexToken, _isLong, _sizeDelta, position.size, position.entryFundingRate);
        uint256 collateralDelta = _transferIn(_collateralToken);
        uint256 collateralDeltaUsd = tokenToUsdMin(_collateralToken, collateralDelta);

        position.collateral = position.collateral.add(collateralDeltaUsd);
        _validate(position.collateral >= fee, 29);

        position.collateral = position.collateral.sub(fee);
        position.entryFundingRate = getEntryFundingRate(_collateralToken, _indexToken, _isLong);
        position.size = position.size.add(_sizeDelta);
        position.lastIncreasedTime = block.timestamp;

        _validate(position.size > 0, 30);
        _validatePosition(position.size, position.collateral);
        validateLiquidation(_account, _collateralToken, _indexToken, _isLong, true);

        // 为潜在盈利兑付预留抵押代币，并增加全池 `reservedAmounts`
        uint256 reserveDelta = usdToTokenMax(_collateralToken, _sizeDelta);
        position.reserveAmount = position.reserveAmount.add(reserveDelta);
        _increaseReservedAmount(_collateralToken, reserveDelta);

        if (_isLong) {
            // `guaranteedUsd` 聚合各多头仓的 (size - collateral)；抵押上扣费会使该差值增加 fee，故先加 size+fee 再减抵押入账
            _increaseGuaranteedUsd(_collateralToken, _sizeDelta.add(fee));
            _decreaseGuaranteedUsd(_collateralToken, collateralDeltaUsd);
            // 用户转入的抵押计入池子可用流动性
            _increasePoolAmount(_collateralToken, collateralDelta);
            // 手续费从仓位抵押扣除，等价于从池子侧减少对应代币
            _decreasePoolAmount(_collateralToken, usdToTokenMin(_collateralToken, fee));
        } else {
            if (globalShortSizes[_indexToken] == 0) {
                globalShortAveragePrices[_indexToken] = price;
            } else {
                globalShortAveragePrices[_indexToken] = getNextGlobalShortAveragePrice(_indexToken, price, _sizeDelta);
            }

            _increaseGlobalShortSize(_indexToken, _sizeDelta);
        }

        emit IncreasePosition(key, _account, _collateralToken, _indexToken, collateralDeltaUsd, _sizeDelta, _isLong, price, fee);
        emit UpdatePosition(key, position.size, position.collateral, position.averagePrice, position.entryFundingRate, position.reserveAmount, position.realisedPnl, price);
    }

    /// @notice 减少仓位或平仓：释放 reserved、结算 PnL；入口校验路由与 gas，核心逻辑见 `_decreasePosition`
    /// @param _collateralDelta 希望从仓位中提走的抵押（USD 刻度下减少量，与代码内 `position.collateral` 一致）
    /// @param _sizeDelta 本次减少的名义规模；全平时等于当前 `position.size`
    /// @param _receiver 接收提出抵押代币的地址
    /// @return 实际转给 `_receiver` 的抵押代币数量（该代币 decimals）
    function decreasePosition(
        address _account,
        address _collateralToken,
        address _indexToken,
        uint256 _collateralDelta,
        uint256 _sizeDelta,
        bool _isLong,
        address _receiver
    ) external override nonReentrant returns (uint256) {
        _validateGasPrice();
        _validateRouter(_account);
        return _decreasePosition(_account, _collateralToken, _indexToken, _collateralDelta, _sizeDelta, _isLong, _receiver);
    }

    /// @dev 按比例释放 `reserve`、经 `_reduceCollateral` 结算盈亏与费用，部分平仓保留仓位否则删除
    /// @param _collateralDelta 与公开 `decreasePosition` 含义相同（USD 刻度）
    /// @param _sizeDelta 与公开接口相同
    /// @return 转给 `_receiver` 的抵押代币数量；若无应付则 0
    function _decreasePosition(
        address _account,
        address _collateralToken,
        address _indexToken,
        uint256 _collateralDelta,
        uint256 _sizeDelta,
        bool _isLong,
        address _receiver
    ) private returns (uint256) {
        vaultUtils.validateDecreasePosition(_account, _collateralToken, _indexToken, _collateralDelta, _sizeDelta, _isLong, _receiver);
        updateCumulativeFundingRate(_collateralToken, _indexToken);

        bytes32 key = getPositionKey(_account, _collateralToken, _indexToken, _isLong);
        Position storage position = positions[key];
        _validate(position.size > 0, 31);
        _validate(position.size >= _sizeDelta, 32);
        _validate(position.collateral >= _collateralDelta, 33);

        uint256 collateral = position.collateral;
        // 缩小作用域，避免 stack too deep。例：减仓一半则释放一半 `reserveAmount`（按比例）
        {
            uint256 reserveDelta = position.reserveAmount.mul(_sizeDelta).div(position.size);
            position.reserveAmount = position.reserveAmount.sub(reserveDelta);
            _decreaseReservedAmount(_collateralToken, reserveDelta);
        }

        (uint256 usdOut, uint256 usdOutAfterFee) = _reduceCollateral(_account, _collateralToken, _indexToken, _collateralDelta, _sizeDelta, _isLong);

        if (position.size != _sizeDelta) {
            position.entryFundingRate = getEntryFundingRate(_collateralToken, _indexToken, _isLong);
            position.size = position.size.sub(_sizeDelta);

            _validatePosition(position.size, position.collateral);
            validateLiquidation(_account, _collateralToken, _indexToken, _isLong, true);

            if (_isLong) {
                _increaseGuaranteedUsd(_collateralToken, collateral.sub(position.collateral));
                _decreaseGuaranteedUsd(_collateralToken, _sizeDelta);
            }

            uint256 price = _isLong ? getMinPrice(_indexToken) : getMaxPrice(_indexToken);
            emit DecreasePosition(key, _account, _collateralToken, _indexToken, _collateralDelta, _sizeDelta, _isLong, price, usdOut.sub(usdOutAfterFee));
            emit UpdatePosition(key, position.size, position.collateral, position.averagePrice, position.entryFundingRate, position.reserveAmount, position.realisedPnl, price);
        } else {
            if (_isLong) {
                _increaseGuaranteedUsd(_collateralToken, collateral);
                _decreaseGuaranteedUsd(_collateralToken, _sizeDelta);
            }

            uint256 price = _isLong ? getMinPrice(_indexToken) : getMaxPrice(_indexToken);
            emit DecreasePosition(key, _account, _collateralToken, _indexToken, _collateralDelta, _sizeDelta, _isLong, price, usdOut.sub(usdOutAfterFee));
            emit ClosePosition(key, position.size, position.collateral, position.averagePrice, position.entryFundingRate, position.reserveAmount, position.realisedPnl);

            delete positions[key];
        }

        if (!_isLong) {
            _decreaseGlobalShortSize(_indexToken, _sizeDelta);
        }

        if (usdOut > 0) {
            if (_isLong) {
                _decreasePoolAmount(_collateralToken, usdToTokenMin(_collateralToken, usdOut));
            }
            uint256 amountOutAfterFees = usdToTokenMin(_collateralToken, usdOutAfterFee);
            _transferOut(_collateralToken, amountOutAfterFees, _receiver);
            return amountOutAfterFees;
        }

        return 0;
    }

    /// @notice 清算 unhealthy 仓位。`liquidationState==2` 时仅调用 `decreasePosition` 全平而非没收式清算。执行期间 `includeAmmPrice=false` 以防 AMM 价操纵清算
    /// @param _account 被清算用户
    /// @param _collateralToken 该仓抵押代币
    /// @param _indexToken 指数标的
    /// @param _isLong 是否多头仓
    /// @param _feeReceiver 领取 `liquidationFeeUsd` 对应抵押代币的地址（通常为清算机器人）
    function liquidatePosition(
        address _account,
        address _collateralToken,
        address _indexToken,
        bool _isLong,
        address _feeReceiver
    ) external override nonReentrant {
        if (inPrivateLiquidationMode) {
            _validate(isLiquidator[msg.sender], 34);
        }

        // 清算路径关闭 AMM 价，降低被操纵清算的风险
        includeAmmPrice = false;

        updateCumulativeFundingRate(_collateralToken, _indexToken);

        bytes32 key = getPositionKey(_account, _collateralToken, _indexToken, _isLong);
        Position memory position = positions[key];
        _validate(position.size > 0, 35);

        (uint256 liquidationState, uint256 marginFees) = validateLiquidation(_account, _collateralToken, _indexToken, _isLong, false);
        _validate(liquidationState != 0, 36);
        if (liquidationState == 2) {
            // 杠杆超限但扣损后仍有剩余抵押：走减仓全平而非没收式清算
            _decreasePosition(_account, _collateralToken, _indexToken, 0, position.size, _isLong, _account);
            includeAmmPrice = true;
            return;
        }

        uint256 feeTokens = usdToTokenMin(_collateralToken, marginFees);
        feeReserves[_collateralToken] = feeReserves[_collateralToken].add(feeTokens);
        emit CollectMarginFees(_collateralToken, marginFees, feeTokens);

        _decreaseReservedAmount(_collateralToken, position.reserveAmount);
        if (_isLong) {
            _decreaseGuaranteedUsd(_collateralToken, position.size.sub(position.collateral));
            _decreasePoolAmount(_collateralToken, usdToTokenMin(_collateralToken, marginFees));
        }

        uint256 markPrice = _isLong ? getMinPrice(_indexToken) : getMaxPrice(_indexToken);
        emit LiquidatePosition(key, _account, _collateralToken, _indexToken, _isLong, position.size, position.collateral, position.reserveAmount, position.realisedPnl, markPrice);

        if (!_isLong && marginFees < position.collateral) {
            uint256 remainingCollateral = position.collateral.sub(marginFees);
            _increasePoolAmount(_collateralToken, usdToTokenMin(_collateralToken, remainingCollateral));
        }

        if (!_isLong) {
            _decreaseGlobalShortSize(_indexToken, position.size);
        }

        delete positions[key];

        // 从池子支付清算人费用；一般假定清算所得足以覆盖该笔
        _decreasePoolAmount(_collateralToken, usdToTokenMin(_collateralToken, liquidationFeeUsd));
        _transferOut(_collateralToken, usdToTokenMin(_collateralToken, liquidationFeeUsd), _feeReceiver);

        includeAmmPrice = true;
    }

    /// @notice 委托 `VaultUtils.validateLiquidation`；返回 (清算状态, 预估 margin 费用)。状态 0=不可清算，非 0 可清算（2 表示杠杆超限需减仓）
    /// @param _raise 为 true 时若不可清算则 revert（供 `increasePosition` 等路径使用）
    /// @return 第一个返回值为清算状态码；第二个为 margin 费用（USD 刻度）
    function validateLiquidation(
        address _account,
        address _collateralToken,
        address _indexToken,
        bool _isLong,
        bool _raise
    ) public view returns (uint256, uint256) {
        return vaultUtils.validateLiquidation(_account, _collateralToken, _indexToken, _isLong, _raise);
    }

    /// @notice 对用户「买入/支付」侧不利的高价（含点差逻辑）
    /// @dev 例：用户从池子「买入」ETH 换出 USDC 时，用高价让用户少拿 ETH。
    /// @param _token 标的代币
    /// @return 价格，精度 `PRICE_PRECISION`
    function getMaxPrice(address _token) public view override returns (uint256) {
        return IVaultPriceFeed(priceFeed).getPrice(_token, true, includeAmmPrice, useSwapPricing);
    }

    /// @notice 对用户「卖出/收回」侧不利的低价
    /// @dev 例：用户向池子「卖出」ETH 时，用低价让用户少拿 USDC。
    /// @param _token 标的代币
    function getMinPrice(address _token) public view override returns (uint256) {
        return IVaultPriceFeed(priceFeed).getPrice(_token, false, includeAmmPrice, useSwapPricing);
    }

    /// @notice 按当前赎回价（对用户不利的 `getMaxPrice`）计算销毁 `_usdbAmount` USDB 可换得的代币数量
    /// @param _usdbAmount USDB 数量（18 位小数）
    /// @return 可赎回的 `_token` 数量（该代币 decimals）
    function getRedemptionAmount(address _token, uint256 _usdbAmount) public view override returns (uint256) {
        uint256 price = getMaxPrice(_token);
        uint256 redemptionAmount = _usdbAmount.mul(PRICE_PRECISION).div(price);
        return adjustForDecimals(redemptionAmount, usdb, _token);
    }

    /// @notice 某代币池用于赎回 USDB 的抵押品数量视图（稳定币与非稳定币公式不同）
    function getRedemptionCollateral(address _token) public view returns (uint256) {
        if (stableTokens[_token]) {
            return poolAmounts[_token];
        }
        uint256 collateral = usdToTokenMin(_token, guaranteedUsd[_token]);
        return collateral.add(poolAmounts[_token]).sub(reservedAmounts[_token]);
    }

    /// @notice `getRedemptionCollateral` 按低价折算的 USD 价值
    function getRedemptionCollateralUsd(address _token) public view returns (uint256) {
        return tokenToUsdMin(_token, getRedemptionCollateral(_token));
    }

    /// @notice 在两种代币精度之间换算数量（乘除 10^decimals 差）
    /// @dev 例：把 6 位 USDC 数量转为与 18 位 USDB 对齐的表示时使用。
    /// @param _amount 以 `_tokenDiv` 精度表示的数量
    /// @param _tokenDiv 除数侧代币（精度来源）
    /// @param _tokenMul 乘数侧代币（目标精度）
    function adjustForDecimals(
        uint256 _amount,
        address _tokenDiv,
        address _tokenMul
    ) public view returns (uint256) {
        uint256 decimalsDiv = _tokenDiv == usdb ? USDB_DECIMALS : tokenDecimals[_tokenDiv];
        uint256 decimalsMul = _tokenMul == usdb ? USDB_DECIMALS : tokenDecimals[_tokenMul];
        return _amount.mul(10**decimalsMul).div(10**decimalsDiv);
    }

    /// @notice 代币数量 -> USD（对用户不利的低价 `getMinPrice`）
    function tokenToUsdMin(address _token, uint256 _tokenAmount) public view override returns (uint256) {
        if (_tokenAmount == 0) {
            return 0;
        }
        uint256 price = getMinPrice(_token);
        uint256 decimals = tokenDecimals[_token];
        return _tokenAmount.mul(price).div(10**decimals);
    }

    /// @notice USD -> 代币数量（对用户多给代币侧：低价，故代币数量偏多）
    function usdToTokenMax(address _token, uint256 _usdAmount) public view returns (uint256) {
        if (_usdAmount == 0) {
            return 0;
        }
        return usdToToken(_token, _usdAmount, getMinPrice(_token));
    }

    /// @notice USD -> 代币数量（对用户少给代币侧：高价，故代币数量偏少）
    function usdToTokenMin(address _token, uint256 _usdAmount) public view returns (uint256) {
        if (_usdAmount == 0) {
            return 0;
        }
        return usdToToken(_token, _usdAmount, getMaxPrice(_token));
    }

    /// @notice 使用指定价格将 USD 换为代币数量（内部统一公式）
    function usdToToken(
        address _token,
        uint256 _usdAmount,
        uint256 _price
    ) public view returns (uint256) {
        if (_usdAmount == 0) {
            return 0;
        }
        uint256 decimals = tokenDecimals[_token];
        return _usdAmount.mul(10**decimals).div(_price);
    }

    /// @notice 返回聚合仓位的各字段；已实现盈亏以绝对值与符号位分别返回
    /// @return 依次为：size, collateral, averagePrice, entryFundingRate, reserveAmount, 已实现盈亏绝对值, 盈亏是否非负, lastIncreasedTime
    function getPosition(
        address _account,
        address _collateralToken,
        address _indexToken,
        bool _isLong
    )
        public
        view
        override
        returns (
            uint256,
            uint256,
            uint256,
            uint256,
            uint256,
            uint256,
            bool,
            uint256
        )
    {
        bytes32 key = getPositionKey(_account, _collateralToken, _indexToken, _isLong);
        Position memory position = positions[key];
        uint256 realisedPnl = position.realisedPnl > 0 ? uint256(position.realisedPnl) : uint256(-position.realisedPnl);
        return (
            position.size, // 0
            position.collateral, // 1
            position.averagePrice, // 2
            position.entryFundingRate, // 3
            position.reserveAmount, // 4
            realisedPnl, // 5
            position.realisedPnl >= 0, // 6
            position.lastIncreasedTime // 7
        );
    }

    /// @notice 仓位主键：账户 + 抵押代币 + 指数代币 + 方向，四元组唯一确定一条聚合仓位
    /// @dev 例：`getPositionKey(0xAlice, WETH, WETH, true)` 为 Alice 的 WETH 本位多单。
    function getPositionKey(
        address _account,
        address _collateralToken,
        address _indexToken,
        bool _isLong
    ) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(_account, _collateralToken, _indexToken, _isLong));
    }

    /// @notice 按 `fundingInterval` 将 `getNextFundingRate` 累加到 `cumulativeFundingRates`（先经 VaultUtils 钩子）
    function updateCumulativeFundingRate(address _collateralToken, address _indexToken) public {
        bool shouldUpdate = vaultUtils.updateCumulativeFundingRate(_collateralToken, _indexToken);
        if (!shouldUpdate) {
            return;
        }

        if (lastFundingTimes[_collateralToken] == 0) {
            lastFundingTimes[_collateralToken] = block.timestamp.div(fundingInterval).mul(fundingInterval);
            return;
        }

        if (lastFundingTimes[_collateralToken].add(fundingInterval) > block.timestamp) {
            return;
        }

        uint256 fundingRate = getNextFundingRate(_collateralToken);
        cumulativeFundingRates[_collateralToken] = cumulativeFundingRates[_collateralToken].add(fundingRate);
        lastFundingTimes[_collateralToken] = block.timestamp.div(fundingInterval).mul(fundingInterval);

        emit UpdateFundingRate(_collateralToken, cumulativeFundingRates[_collateralToken]);
    }

    /// @notice 下一时段资金费率增量：与 `reservedAmounts/poolAmounts`（利用率）及稳定币因子成正比
    function getNextFundingRate(address _token) public view override returns (uint256) {
        if (lastFundingTimes[_token].add(fundingInterval) > block.timestamp) {
            return 0;
        }

        uint256 intervals = block.timestamp.sub(lastFundingTimes[_token]).div(fundingInterval);
        uint256 poolAmount = poolAmounts[_token];
        if (poolAmount == 0) {
            return 0;
        }

        uint256 _fundingRateFactor = stableTokens[_token] ? stableFundingRateFactor : fundingRateFactor;
        return _fundingRateFactor.mul(reservedAmounts[_token]).mul(intervals).div(poolAmount);
    }

    /// @notice 池子利用率：reservedAmounts / poolAmounts（按 FUNDING_RATE_PRECISION 缩放）
    function getUtilisation(address _token) public view returns (uint256) {
        uint256 poolAmount = poolAmounts[_token];
        if (poolAmount == 0) {
            return 0;
        }

        return reservedAmounts[_token].mul(FUNDING_RATE_PRECISION).div(poolAmount);
    }

    /// @notice 仓位当前杠杆 = size / collateral（基点制分子为 10000）
    function getPositionLeverage(
        address _account,
        address _collateralToken,
        address _indexToken,
        bool _isLong
    ) public view returns (uint256) {
        bytes32 key = getPositionKey(_account, _collateralToken, _indexToken, _isLong);
        Position memory position = positions[key];
        _validate(position.collateral > 0, 37);
        return position.size.mul(BASIS_POINTS_DIVISOR).div(position.collateral);
    }

    /// @notice 加仓后的下一加权均价：多头/空头公式不同，并考虑未实现盈亏对分母的修正
    /// @dev 多头: nextAvg ≈ nextPrice * nextSize / (nextSize ± delta)；空头对称
    /// @param _nextPrice 本次成交侧价格（开仓/加多用 `getMaxPrice` 或 `getMinPrice` 取决于方向）
    /// @param _sizeDelta 本次新增名义；例：原 10000 再加 3000，则 `_size` 为旧值、`_sizeDelta` 为 3000
    function getNextAveragePrice(
        address _indexToken,
        uint256 _size,
        uint256 _averagePrice,
        bool _isLong,
        uint256 _nextPrice,
        uint256 _sizeDelta,
        uint256 _lastIncreasedTime
    ) public view returns (uint256) {
        (bool hasProfit, uint256 delta) = getDelta(_indexToken, _size, _averagePrice, _isLong, _lastIncreasedTime);
        uint256 nextSize = _size.add(_sizeDelta);
        uint256 divisor;
        if (_isLong) {
            divisor = hasProfit ? nextSize.add(delta) : nextSize.sub(delta);
        } else {
            divisor = hasProfit ? nextSize.sub(delta) : nextSize.add(delta);
        }
        return _nextPrice.mul(nextSize).div(divisor);
    }

    /// @notice 全局空头在新增规模后的加权均价（与单仓 `getNextAveragePrice` 思路类似）
    function getNextGlobalShortAveragePrice(
        address _indexToken,
        uint256 _nextPrice,
        uint256 _sizeDelta
    ) public view returns (uint256) {
        uint256 size = globalShortSizes[_indexToken];
        uint256 averagePrice = globalShortAveragePrices[_indexToken];
        uint256 priceDelta = averagePrice > _nextPrice ? averagePrice.sub(_nextPrice) : _nextPrice.sub(averagePrice);
        uint256 delta = size.mul(priceDelta).div(averagePrice);
        bool hasProfit = averagePrice > _nextPrice;

        uint256 nextSize = size.add(_sizeDelta);
        uint256 divisor = hasProfit ? nextSize.sub(delta) : nextSize.add(delta);

        return _nextPrice.mul(nextSize).div(divisor);
    }

    /// @notice 当前价相对全局空头均价是否整体盈利及盈亏规模（用于风控/展示）
    function getGlobalShortDelta(address _token) public view returns (bool, uint256) {
        uint256 size = globalShortSizes[_token];
        if (size == 0) {
            return (false, 0);
        }

        uint256 nextPrice = getMaxPrice(_token);
        uint256 averagePrice = globalShortAveragePrices[_token];
        uint256 priceDelta = averagePrice > nextPrice ? averagePrice.sub(nextPrice) : nextPrice.sub(averagePrice);
        uint256 delta = size.mul(priceDelta).div(averagePrice);
        bool hasProfit = averagePrice > nextPrice;

        return (hasProfit, delta);
    }

    /// @notice 某仓相对开仓均价的浮动盈亏方向与规模
    function getPositionDelta(
        address _account,
        address _collateralToken,
        address _indexToken,
        bool _isLong
    ) public view returns (bool, uint256) {
        bytes32 key = getPositionKey(_account, _collateralToken, _indexToken, _isLong);
        Position memory position = positions[key];
        return getDelta(_indexToken, position.size, position.averagePrice, _isLong, position.lastIncreasedTime);
    }

    /// @notice 按当前标记价与均价计算名义盈亏规模；若在 `minProfitTime` 内且盈利小于 `minProfitBps` 则视为 0
    /// @param _size 当前名义规模；例：与 `position.size` 相同
    /// @param _averagePrice 持仓均价（`PRICE_PRECISION`）
    /// @param _lastIncreasedTime 最近加仓时间，与 `minProfitTime` 联合判断「是否取消最小盈利门槛」
    function getDelta(
        address _indexToken,
        uint256 _size,
        uint256 _averagePrice,
        bool _isLong,
        uint256 _lastIncreasedTime
    ) public view override returns (bool, uint256) {
        _validate(_averagePrice > 0, 38);
        uint256 price = _isLong ? getMinPrice(_indexToken) : getMaxPrice(_indexToken);
        uint256 priceDelta = _averagePrice > price ? _averagePrice.sub(price) : price.sub(_averagePrice);
        uint256 delta = _size.mul(priceDelta).div(_averagePrice);

        bool hasProfit;

        if (_isLong) {
            hasProfit = price > _averagePrice;
        } else {
            hasProfit = _averagePrice > price;
        }

        // 超过 `minProfitTime` 后不再施加最小盈利门槛；门槛用于减轻短线抢跑
        uint256 minBps = block.timestamp > _lastIncreasedTime.add(minProfitTime) ? 0 : minProfitBasisPoints[_indexToken];
        if (hasProfit && delta.mul(BASIS_POINTS_DIVISOR) <= _size.mul(minBps)) {
            delta = 0;
        }

        return (hasProfit, delta);
    }

    /// @notice 新开/更新仓位应写入的 `entryFundingRate`（委托 VaultUtils）
    function getEntryFundingRate(
        address _collateralToken,
        address _indexToken,
        bool _isLong
    ) public view returns (uint256) {
        return vaultUtils.getEntryFundingRate(_collateralToken, _indexToken, _isLong);
    }

    /// @notice 自 `entryFundingRate` 至今应付资金费（USD 计价精度）
    function getFundingFee(
        address _account,
        address _collateralToken,
        address _indexToken,
        bool _isLong,
        uint256 _size,
        uint256 _entryFundingRate
    ) public view returns (uint256) {
        return vaultUtils.getFundingFee(_account, _collateralToken, _indexToken, _isLong, _size, _entryFundingRate);
    }

    /// @notice 开仓/加仓/减仓对应仓位费（不含资金费）
    function getPositionFee(
        address _account,
        address _collateralToken,
        address _indexToken,
        bool _isLong,
        uint256 _sizeDelta
    ) public view returns (uint256) {
        return vaultUtils.getPositionFee(_account, _collateralToken, _indexToken, _isLong, _sizeDelta);
    }

    /// @notice 动态税负/返点基点：与池子当前负债相对目标值的偏离有关（委托 VaultUtils）
    /// @dev 典型情形：远离目标时增负债高返点、减负债高税；近目标则相反；大额拆分应近似等价
    function getFeeBasisPoints(
        address _token,
        uint256 _usdbDelta,
        uint256 _feeBasisPoints,
        uint256 _taxBasisPoints,
        bool _increment
    ) public view override returns (uint256) {
        return vaultUtils.getFeeBasisPoints(_token, _usdbDelta, _feeBasisPoints, _taxBasisPoints, _increment);
    }

    /// @notice 按权重在 USDB 总供应中分摊得到的该代币池「目标」USDB 负债
    function getTargetUsdbAmount(address _token) public view override returns (uint256) {
        uint256 supply = IERC20(usdb).totalSupply();
        if (supply == 0) {
            return 0;
        }
        uint256 weight = tokenWeights[_token];
        return weight.mul(supply).div(totalTokenWeights);
    }

    /// @dev 减仓核心：按规模比例结算盈亏、更新 `realisedPnl`、从池子收付代币，并返回毛/净 USD 应付额
    /// @param _collateralDelta 用户请求减少的抵押（USD）；例：仅减仓不提现时传 0
    /// @param _sizeDelta 本次减少的名义；全平时等于平仓前 `position.size`
    /// @return usdOut 应付用户的 USD 总额（扣费前逻辑毛额）；usdOutAfterFee 扣费后净额
    function _reduceCollateral(
        address _account,
        address _collateralToken,
        address _indexToken,
        uint256 _collateralDelta,
        uint256 _sizeDelta,
        bool _isLong
    ) private returns (uint256, uint256) {
        bytes32 key = getPositionKey(_account, _collateralToken, _indexToken, _isLong);
        Position storage position = positions[key];

        uint256 fee = _collectMarginFees(_account, _collateralToken, _indexToken, _isLong, _sizeDelta, position.size, position.entryFundingRate);
        bool hasProfit;
        uint256 adjustedDelta;

        {
            (bool _hasProfit, uint256 delta) = getDelta(_indexToken, position.size, position.averagePrice, _isLong, position.lastIncreasedTime);
            hasProfit = _hasProfit;
            // 按减仓比例分摊名义盈亏
            adjustedDelta = _sizeDelta.mul(delta).div(position.size);
        }

        uint256 usdOut;
        // 盈利：增加已实现盈亏；空头盈利从池子划出代币兑付
        if (hasProfit && adjustedDelta > 0) {
            usdOut = adjustedDelta;
            position.realisedPnl = position.realisedPnl + int256(adjustedDelta);

            if (!_isLong) {
                uint256 tokenAmount = usdToTokenMin(_collateralToken, adjustedDelta);
                _decreasePoolAmount(_collateralToken, tokenAmount);
            }
        }

        if (!hasProfit && adjustedDelta > 0) {
            position.collateral = position.collateral.sub(adjustedDelta);

            // 亏损：空头亏损代币回流池子；多头亏损已在加仓时把抵押并入池子，此处不再重复加池
            if (!_isLong) {
                uint256 tokenAmount = usdToTokenMin(_collateralToken, adjustedDelta);
                _increasePoolAmount(_collateralToken, tokenAmount);
            }

            position.realisedPnl = position.realisedPnl - int256(adjustedDelta);
        }

        // 用户显式减少的抵押部分计入应付 USD
        if (_collateralDelta > 0) {
            usdOut = usdOut.add(_collateralDelta);
            position.collateral = position.collateral.sub(_collateralDelta);
        }

        // 全平：剩余抵押一并计入应付
        if (position.size == _sizeDelta) {
            usdOut = usdOut.add(position.collateral);
            position.collateral = 0;
        }

        // 应付大于手续费则直接从应付中扣费；否则从剩余抵押扣，多头需同步减池
        uint256 usdOutAfterFee = usdOut;
        if (usdOut > fee) {
            usdOutAfterFee = usdOut.sub(fee);
        } else {
            position.collateral = position.collateral.sub(fee);
            if (_isLong) {
                uint256 feeTokens = usdToTokenMin(_collateralToken, fee);
                _decreasePoolAmount(_collateralToken, feeTokens);
            }
        }

        emit UpdatePnl(key, hasProfit, adjustedDelta);

        return (usdOut, usdOutAfterFee);
    }

    /// @dev 规模与抵押一致性：无仓则无抵押；有仓则规模不小于抵押（USD）
    function _validatePosition(uint256 _size, uint256 _collateral) private view {
        if (_size == 0) {
            _validate(_collateral == 0, 39);
            return;
        }
        _validate(_size >= _collateral, 40);
    }

    /// @dev 调用方可为账户本人、主 `router`、或该账户已 `addRouter` 的路由
    function _validateRouter(address _account) private view {
        if (msg.sender == _account) {
            return;
        }
        if (msg.sender == router) {
            return;
        }
        _validate(approvedRouters[_account][msg.sender], 41);
    }

    /// @dev 多头：抵押与指数同币且非稳定币；空头：稳定币抵押 + 非稳定可做空指数
    function _validateTokens(
        address _collateralToken,
        address _indexToken,
        bool _isLong
    ) private view {
        if (_isLong) {
            _validate(_collateralToken == _indexToken, 42);
            _validate(whitelistedTokens[_collateralToken], 43);
            _validate(!stableTokens[_collateralToken], 44);
            return;
        }

        _validate(whitelistedTokens[_collateralToken], 45);
        _validate(stableTokens[_collateralToken], 46);
        _validate(!stableTokens[_indexToken], 47);
        _validate(shortableTokens[_indexToken], 48);
    }

    /// @dev 从输出代币中扣费并入 `feeReserves`，返回税后数量
    function _collectSwapFees(
        address _token,
        uint256 _amount,
        uint256 _feeBasisPoints
    ) private returns (uint256) {
        uint256 afterFeeAmount = _amount.mul(BASIS_POINTS_DIVISOR.sub(_feeBasisPoints)).div(BASIS_POINTS_DIVISOR);
        uint256 feeAmount = _amount.sub(afterFeeAmount);
        feeReserves[_token] = feeReserves[_token].add(feeAmount);
        emit CollectSwapFees(_token, tokenToUsdMin(_token, feeAmount), feeAmount);
        return afterFeeAmount;
    }

    /// @dev 合并仓位费与资金费，按抵押代币计入 `feeReserves`，返回费用 USD 合计
    function _collectMarginFees(
        address _account,
        address _collateralToken,
        address _indexToken,
        bool _isLong,
        uint256 _sizeDelta,
        uint256 _size,
        uint256 _entryFundingRate
    ) private returns (uint256) {
        uint256 feeUsd = getPositionFee(_account, _collateralToken, _indexToken, _isLong, _sizeDelta);

        uint256 fundingFee = getFundingFee(_account, _collateralToken, _indexToken, _isLong, _size, _entryFundingRate);
        feeUsd = feeUsd.add(fundingFee);

        uint256 feeTokens = usdToTokenMin(_collateralToken, feeUsd);
        feeReserves[_collateralToken] = feeReserves[_collateralToken].add(feeTokens);

        emit CollectMarginFees(_collateralToken, feeUsd, feeTokens);
        return feeUsd;
    }

    /// @dev 根据余额差计算本次转入代币数量并更新 `tokenBalances`
    function _transferIn(address _token) private returns (uint256) {
        uint256 prevBalance = tokenBalances[_token];
        uint256 nextBalance = IERC20(_token).balanceOf(address(this));
        tokenBalances[_token] = nextBalance;

        return nextBalance.sub(prevBalance);
    }

    /// @dev 转出后代同步 `tokenBalances`
    function _transferOut(
        address _token,
        uint256 _amount,
        address _receiver
    ) private {
        IERC20(_token).safeTransfer(_receiver, _amount);
        tokenBalances[_token] = IERC20(_token).balanceOf(address(this));
    }

    /// @dev 将 `tokenBalances` 设为链上实际余额（用于 burn 等非 `_transferOut` 路径）
    function _updateTokenBalance(address _token) private {
        uint256 nextBalance = IERC20(_token).balanceOf(address(this));
        tokenBalances[_token] = nextBalance;
    }

    /// @dev 增加池子可用量并校验不超过合约实际持币
    function _increasePoolAmount(address _token, uint256 _amount) private {
        poolAmounts[_token] = poolAmounts[_token].add(_amount);
        uint256 balance = IERC20(_token).balanceOf(address(this));
        _validate(poolAmounts[_token] <= balance, 49);
        emit IncreasePoolAmount(_token, _amount);
    }

    /// @dev 减少池子可用量并保证不低于已预留量
    function _decreasePoolAmount(address _token, uint256 _amount) private {
        poolAmounts[_token] = poolAmounts[_token].sub(_amount, "Vault: poolAmount exceeded");
        _validate(reservedAmounts[_token] <= poolAmounts[_token], 50);
        emit DecreasePoolAmount(_token, _amount);
    }

    /// @dev swap 后池子不得低于 `bufferAmounts`
    function _validateBufferAmount(address _token) private view {
        if (poolAmounts[_token] < bufferAmounts[_token]) {
            revert("Vault: poolAmount < buffer");
        }
    }

    /// @dev 增加 USDB 负债记账并可选校验 `maxUsdbAmounts`
    function _increaseUsdbAmount(address _token, uint256 _amount) private {
        usdbAmounts[_token] = usdbAmounts[_token].add(_amount);
        uint256 maxUsdbAmount = maxUsdbAmounts[_token];
        if (maxUsdbAmount != 0) {
            _validate(usdbAmounts[_token] <= maxUsdbAmount, 51);
        }
        emit IncreaseUsdbAmount(_token, _amount);
    }

    function _decreaseUsdbAmount(address _token, uint256 _amount) private {
        uint256 value = usdbAmounts[_token];
        // 多资产铸 USDB 时单池负债可能「减过头」，下限钉在 0
        if (value <= _amount) {
            usdbAmounts[_token] = 0;
            emit DecreaseUsdbAmount(_token, value);
            return;
        }
        usdbAmounts[_token] = value.sub(_amount);
        emit DecreaseUsdbAmount(_token, _amount);
    }

    /// @dev 增加预留并保证不超过池子可用
    function _increaseReservedAmount(address _token, uint256 _amount) private {
        reservedAmounts[_token] = reservedAmounts[_token].add(_amount);
        _validate(reservedAmounts[_token] <= poolAmounts[_token], 52);
        emit IncreaseReservedAmount(_token, _amount);
    }

    /// @dev 释放预留抵押
    function _decreaseReservedAmount(address _token, uint256 _amount) private {
        reservedAmounts[_token] = reservedAmounts[_token].sub(_amount, "Vault: insufficient reserve");
        emit DecreaseReservedAmount(_token, _amount);
    }

    /// @dev 多头担保 USD 增加（影响赎回侧估值）
    function _increaseGuaranteedUsd(address _token, uint256 _usdAmount) private {
        guaranteedUsd[_token] = guaranteedUsd[_token].add(_usdAmount);
        emit IncreaseGuaranteedUsd(_token, _usdAmount);
    }

    /// @dev 多头担保 USD 减少
    function _decreaseGuaranteedUsd(address _token, uint256 _usdAmount) private {
        guaranteedUsd[_token] = guaranteedUsd[_token].sub(_usdAmount);
        emit DecreaseGuaranteedUsd(_token, _usdAmount);
    }

    /// @dev 增加全局空头名义并校验 `maxGlobalShortSizes`
    function _increaseGlobalShortSize(address _token, uint256 _amount) private {
        globalShortSizes[_token] = globalShortSizes[_token].add(_amount);

        uint256 maxSize = maxGlobalShortSizes[_token];
        if (maxSize != 0) {
            require(globalShortSizes[_token] <= maxSize, "Vault: max shorts exceeded");
        }
    }

    /// @dev 减少全局空头名义（下溢时归零）
    function _decreaseGlobalShortSize(address _token, uint256 _amount) private {
        uint256 size = globalShortSizes[_token];
        if (_amount > size) {
            globalShortSizes[_token] = 0;
            return;
        }

        globalShortSizes[_token] = size.sub(_amount);
    }

    /// @dev 用内部函数代替 modifier 以减小合约体积
    function _onlyGov() private view {
        _validate(msg.sender == gov, 53);
    }

    function _validateManager() private view {
        if (inManagerMode) {
            _validate(isManager[msg.sender], 54);
        }
    }

    function _validateGasPrice() private view {
        if (maxGasPrice == 0) {
            return;
        }
        _validate(tx.gasprice <= maxGasPrice, 55);
    }

    /// @dev 统一 require，错误文案来自 `errors[_errorCode]`
    function _validate(bool _condition, uint256 _errorCode) private view {
        require(_condition, errors[_errorCode]);
    }
}