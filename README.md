# SwapBased Perps 合约 — 学习与面试指南

本文面向希望**从架构到细节**掌握本仓库、并应对技术面试的读者。叙述尽量通俗，并与仓库内合约路径对照，便于自行下钻源码。

---

## 0. 仓库现状说明

- 本仓库主体为 `**contracts/`** 下的 Solidity 源码（以 **0.6.12** 为主），另含根目录 `**funding.json`**（与 Retro 等资助元数据相关）。
- **未发现**根目录 `README`、`package.json`、Hardhat/Foundry 等构建配置；学习以**阅读合约**为主。若需本地编译或跑测试，请自行初始化工具链（如 Foundry/Hardhat）并处理 `pragma`、多版本文件混用等问题。
- 个别文件（例如 `[contracts/reward/BlpToken.sol](contracts/reward/BlpToken.sol)`）在单文件内嵌入了 OpenZeppelin 片段并以另一 `pragma` 声明合约，属于仓库特殊组织方式，阅读时注意从文件后部定位 `contract BlpToken`。

---

## 1. 项目一句话与术语表

**一句话**：这是一个**单资金池（Vault）+ 预言机定价**的永续/现货系统：流动性提供者获得 **BLP** 份额；交易者开多开空由 **Vault** 记账；池子负债以 **USDB** 等形式与资产权重联动；价格来自 **Chainlink 等主预言机**，并可配合 **FastPriceFeed** 等次价格组件。


| 术语                 | 含义                                                                                                                                                         |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Vault**          | 核心金库合约，持有白名单代币、记录仓位与池子账务，执行 swap、铸销 USDB、加减仓、清算。见 `[contracts/core/Vault.sol](contracts/core/Vault.sol)`。                                                  |
| **USDB**           | 与美元记账对齐的代币符号（名称多为 "USD Base"），由 Vault 铸造/销毁，用于负债与赎回逻辑。见 `[contracts/tokens/USDB.sol](contracts/tokens/USDB.sol)`。                                          |
| **BLP**            | 流动性提供者份额代币（命名上类似常见 GLP 模型），通过 **BlpManager** 与 Vault 交互铸造/赎回。                                                                                              |
| **Router**         | 用户入口：swap、直接入池、加减仓等，将代币转入 Vault 并调用 Vault。见 `[contracts/core/Router.sol](contracts/core/Router.sol)`。                                                      |
| **PositionRouter** | **两阶段**执行：用户先创建 Increase/Decrease 请求，由 **keeper** 在满足延迟与可接受价格等条件下执行，降低过时价与抢跑风险。见 `[contracts/core/PositionRouter.sol](contracts/core/PositionRouter.sol)`。 |
| **VaultPriceFeed** | Vault 使用的统一价格出口，可组合主预言机与次价格、点差、稳定币限制等。见 `[contracts/core/VaultPriceFeed.sol](contracts/core/VaultPriceFeed.sol)`。                                          |
| **VaultUtils**     | 清算条件、手续费（仓位费/资金费）、swap/USDB 费率等校验与计算，从 Vault 外置逻辑便于调整。见 `[contracts/core/VaultUtils.sol](contracts/core/VaultUtils.sol)`。                                  |
| **ShortsTracker**  | 维护与全局空头相关的辅助价格/数据（如全局空头均价），与 Vault 内 `globalShortSizes` 等配合。见 `[contracts/core/ShortsTracker.sol](contracts/core/ShortsTracker.sol)`。                      |


---

## 2. 整体架构（模块地图）

### 2.1 结构图

```mermaid
flowchart LR
    subgraph users [用户与运营]
        Trader[交易者]
        LP[流动性提供者]
        Keeper[Keeper]
        Gov[治理多签]
    end

    subgraph entry [入口层]
        Router[Router]
        PositionRouter[PositionRouter]
        OrderBook[OrderBook]
    end

    subgraph core [核心]
        Vault[Vault]
        VaultUtils[VaultUtils]
        BlpManager[BlpManager]
    end

    subgraph price [价格]
        VaultPriceFeed[VaultPriceFeed]
        PriceFeed[PriceFeed_Chainlink]
        FastPriceFeed[FastPriceFeed]
    end

    subgraph tokens [代币]
        USDB[USDB]
        BLP[BLP]
    end

    Trader --> Router
    Trader --> PositionRouter
    Trader --> OrderBook
    LP --> BlpManager

    Router --> Vault
    PositionRouter --> Vault
    OrderBook --> Vault

    Vault --> VaultUtils
    Vault --> VaultPriceFeed
    VaultPriceFeed --> PriceFeed
    VaultPriceFeed --> FastPriceFeed

    Vault --> USDB
    BlpManager --> Vault
    BlpManager --> BLP

    Keeper --> PositionRouter
    Gov --> Timelock[Timelock类合约]
```



上图侧重**角色与模块归属**；下面补充**分层视图**、**合约间依赖**与**典型交互路径**（与源码调用链一致）。

### 2.1.1 分层整体架构图

自上而下：**谁发起请求 → 谁编排 → 谁持币记账 → 价格从哪来 → 代币凭证**。

```mermaid
flowchart TB
    subgraph L1[用户与自动化]
        U[交易者 / LP]
        K[Keeper / 清算人]
    end

    subgraph L2[入口与编排]
        R[Router<br/>同步 swap / 加减仓]
        PR[PositionRouter<br/>延迟请求 → 执行]
        OB[OrderBook<br/>限价 / 触发单]
        PM[PositionManager<br/>与 OrderBook 协作执行]
        BM[BlpManager<br/>LP 增减流动性]
    end

    subgraph L3[核心状态机]
        V[Vault<br/>资产 / 仓位 / 费用 / 资金费]
        VU[VaultUtils<br/>清算 / 费率 / 资金费公式]
    end

    subgraph L4[价格]
        VPF[VaultPriceFeed]
        CL[主预言机<br/>如 Chainlink]
        FP[次价格<br/>如 FastPriceFeed]
    end

    subgraph L5[代币]
        USDB[USDB]
        BLP[BLP]
    end

    U --> R
    U --> PR
    U --> OB
    U --> BM
    K --> PR
    K --> OB
    R --> V
    PR --> R
    OB --> R
    OB --> V
    PM --> OB
    BM --> V
    V --> VU
    V --> VPF
    VPF --> CL
    VPF --> FP
    V --> USDB
    BM --> BLP
```



说明：`PositionRouter` 继承 `BasePositionManager`，执行加减仓时通过 `**IRouter.pluginIncreasePosition` / `pluginDecreasePosition**` 调用 `Router`，再由 `Router` 调 `Vault`（见 `[BasePositionManager.sol](contracts/core/BasePositionManager.sol)`）；`swap` 路径上也可直接 `**IVault.swap**`（同文件 `_vaultSwap`）。

### 2.1.2 核心合约依赖关系（数据与控制流）

```mermaid
flowchart LR
    subgraph entry[入口层]
        Router
        PositionRouter
        OrderBook
        BlpManager
    end

    V[Vault]

    subgraph helpers[辅助]
        VaultUtils
        VaultPriceFeed
        ShortsTracker
    end

    USDB[(USDB)]

    Router --> V
    PositionRouter --> Router
    PositionRouter --> V
    OrderBook --> Router
    OrderBook --> V
    BlpManager --> V

    V --> VaultUtils
    V --> VaultPriceFeed
    V -. 可选更新/读取 .-> ShortsTracker
    V --> USDB
```



- **实线**：主调用链；`PositionRouter` 对仓位变更**优先经 Router 插件入口**，对 `path` 上换币可直调 `Vault.swap`。
- **ShortsTracker**：与全局空头数据协同，非每笔交易必经（虚线表示弱耦合）。

### 2.1.3 交互逻辑图：四条典型路径

#### A. 同步路径（用户 → Router → Vault）

用户在同一笔交易内完成：**授权 Router → 代币转入 Vault → 立即 swap 或加减仓**。适合接受当前价、无需延迟的场景。

```mermaid
sequenceDiagram
    participant User
    participant Router
    participant Vault
    participant Feed as VaultPriceFeed

    User->>Router: swap / increasePosition / decreasePosition
    Router->>Vault: transferFrom 用户代币入金库
    Router->>Vault: swap / increasePosition / decreasePosition
    Vault->>Feed: getMinPrice / getMaxPrice
    Vault->>Vault: 更新 pool / 仓位 / 费用
    Vault-->>User: 转出代币或完成仓位记账
```



#### B. 延迟路径（PositionRouter：创建请求 → Keeper 执行）

用户先创建 **Increase/Decrease** 请求并支付 `**executionFee`**；Keeper 在 延迟与 acceptablePrice 满足后执行。内部通过 `**Router.plugin*`** 调 `**Vault**`（执行前 `BasePositionManager` 可能经 **Timelock.enableLeverage** 打开杠杆开关，见源码）。

```mermaid
sequenceDiagram
    participant User
    participant PR as PositionRouter
    participant K as Keeper
    participant Router
    participant Vault

    User->>PR: createIncreasePosition / createDecreasePosition
    PR->>PR: 落库请求 + 收取 executionFee
    Note over PR: 等待 minBlockDelay / minTimeDelayPublic 等

    K->>PR: executeIncreasePosition / executeDecreasePosition
    PR->>Vault: 可能先 swap（path）等
    PR->>Router: pluginIncreasePosition / pluginDecreasePosition
    Router->>Vault: increasePosition / decreasePosition
    Vault-->>User: 仓位更新 / 抵押转出
```



#### C. 限价路径（OrderBook：挂单 → Keeper 执行）

用户设置 **触发价、执行费**；Keeper 在条件满足时 `**execute*`**，订单合约再调用 `**Router` / `Vault`** 完成成交（见 `[OrderBook.sol](contracts/core/OrderBook.sol)` 注释：*由 keeper 在条件满足时执行并调用 Router/Vault*）。

```mermaid
sequenceDiagram
    participant User
    participant OB as OrderBook
    participant K as Keeper
    participant Router
    participant Vault

    User->>OB: 创建 Increase / Decrease / Swap 等订单
    K->>OB: execute*（触发价与余额等满足）
    OB->>Router: 转入代币 + 调用 swap / 插件加减仓
    OB->>Vault: 部分路径直接调 Vault
    Vault-->>User: 成交 / 仓位变化
```



#### D. LP 路径（BlpManager → Vault ↔ BLP）

流动性提供者通过 **BlpManager** 增减流动性，Vault 更新 **AUM/池子**，用户持有 **BLP** 份额；与交易侧盈亏在同一 **Vault** 内对冲记账。

```mermaid
flowchart LR
    LP[LP] --> BM[BlpManager]
    BM --> V[Vault<br/>addLiquidity / removeLiquidity]
    BM --> BLP[(BLP 份额)]
    V --> AUM[池子 AUM / 权重负债]
```



### 2.2 目录速览（`contracts/`）


| 目录                                       | 作用                                                                        |
| ---------------------------------------- | ------------------------------------------------------------------------- |
| `[core/](contracts/core/)`               | **Vault、Router、PositionRouter、OrderBook、BlpManager、ShortsTracker** 等核心业务。 |
| `[oracle/](contracts/oracle/)`           | Chainlink 封装、**FastPriceFeed**、事件等。                                       |
| `[tokens/](contracts/tokens/)`           | **USDB**、WETH、收益类代币、Yield 分配等。                                            |
| `[reward/](contracts/reward/)`           | **RewardRouter、RewardTracker、RewardDistributor**、es 类激励与 **BlpToken** 等。  |
| `[staking/](contracts/staking/)`         | 质押 BLP、Vester 线性释放等。                                                      |
| `[referrals/](contracts/referrals/)`     | **ReferralStorage** 推荐码与分层返佣配置。                                           |
| `[peripherals/](contracts/peripherals/)` | **Reader**（只读聚合）、**Timelock**、批量转账等。                                      |
| `[libraries/](contracts/libraries/)`     | SafeMath、ERC20、工具库（与 OpenZeppelin 风格类似）。                                  |


---

## 3. 设计思路（面试常问「为什么」）

### 3.1 为什么是 Oracle 池，而不是纯 AMM 曲线做永续？

- **定价**：永续与现货的成交价格主要来自 **预言机（及配置的点差、次价格）**，而不是像 Uniswap 那样由池内 x·y=k 即时决定。
- **池子角色**：池子主要提供**流动性与对手方盈亏结算**；多空盈亏通过 Vault 的记账与代币划转完成，与「恒定乘积做市」有本质区别。

### 3.2 为什么核心状态集中在 Vault？

- **优点**：仓位、资产、费用、资金费累计等**强一致**，减少跨合约同步错误。
- **代价**：Vault **攻击面与审计责任集中**；升级与参数错误影响面大。

### 3.3 Router、Plugin、`approvedRouters` 在做什么？

- `[Router.sol](contracts/core/Router.sol)` 作为用户习惯入口，把代币 `transferFrom` 用户进 Vault，再调用 Vault。
- **插件（plugins）**：用户可 **approvePlugin**，允许受信合约以 **pluginTransfer / pluginIncreasePosition / pluginDecreasePosition** 代为操作，便于组合策略或上层产品，同时用 `approvedPlugins[user][plugin]` 限制授权。

### 3.4 PositionRouter 为何采用「请求 → 执行」两阶段？

- 用户提交请求时附带 **acceptablePrice、executionFee、延迟窗口** 等；**Keeper** 在链上条件满足时执行，减轻用户交易与预言机更新不同步的问题，并一定程序上约束**不利价格下成交**与 MEV 空间（具体仍依赖参数与机制设计）。

### 3.5 VaultUtils 外置的意义

- 清算判定、手续费公式等放在 `[VaultUtils.sol](contracts/core/VaultUtils.sol)`，Vault 通过 `validateLiquidation` 等视图调用；**逻辑可迭代**而不必把所有分支写死在 Vault 内（仍需治理权限部署与切换）。

---

## 4. Vault 核心数据模型

### 4.1 仓位键与 `Position`

- 仓位唯一键：`[getPositionKey](contracts/core/Vault.sol)`  
`keccak256(abi.encodePacked(account, collateralToken, indexToken, isLong))`  
- **含义**：同一账户下，**抵押品、指数标的、多空方向** 确定一条仓位；加仓减仓都更新同一 `bytes32 key`。
- `**encodePacked` 面试点**：此处均为 **定长类型**（`address` 等），无动态数组拼接歧义；若面试泛化为「动态类型拼接」则需警惕哈希碰撞叙述。

`Position` 内含 `size、collateral、averagePrice、entryFundingRate、reserveAmount、realisedPnl、lastIncreasedTime` 等，对应名义头寸、抵押、开仓均价、入场时累计资金费率快照等。

### 4.2 几类「余额」与映射（高频）


| 变量                                            | 通俗理解                                                                |
| --------------------------------------------- | ------------------------------------------------------------------- |
| `tokenBalances`                               | Vault 内某代币**账面总余额**（用于核对转入量等）。                                      |
| `poolAmounts`                                 | 可参与做市/兑付的**池子可用量**（与抵押锁定等区分）。                                       |
| `reservedAmounts`                             | 为**杠杆仓位预留**、不应被 swap 挪用的部分。                                         |
| `bufferAmounts`                               | **缓冲**：swap 时保留不低于某数量，避免流动性被完全换空影响仓位。                               |
| `usdbAmounts`                                 | 按代币维度跟踪与 **USDB 负债**相关的记账（铸销与权重联动）。                                 |
| `guaranteedUsd`                               | 与多头等相关的**美元担保估计**，用于 USDB 赎回价值等逻辑（Vault 内注释说明其为估计值，极端行情后可能需依赖清算修正）。 |
| `feeReserves`                                 | 费用累计在 Vault 内以代币形式沉淀。                                               |
| `cumulativeFundingRates` / `lastFundingTimes` | **累计资金费率**与上次更新对齐的时间，用于计算持仓资金费。                                     |


### 4.3 全局空头与 ShortsTracker

- Vault 中维护 `globalShortSizes`、`globalShortAveragePrices` 等。
- `[ShortsTracker.sol](contracts/core/ShortsTracker.sol)` 在 **handler** 权限下更新**全局空头均价**等；当 `isGlobalShortDataReady` 为真时才参与更新。用于**与指数价格对比的空头侧风险/定价辅助**（具体数值消费点在 Vault 及相关视图）。

### 4.4 价格取用：对用户「最不利」原则

- **开多 / 加多**等对用户不利方向用 **较高买价**（`getMaxPrice`）；**平多**等用较低卖价（`getMinPrice`）。
- **空头**方向对称（开空用 `getMinPrice`，平仓用 `getMaxPrice`）。  
- 目的：**保守**估计对用户与池子的即时损益，降低预言机被短期操纵时的不利成交。

---

## 5. 关键业务流程

### 5.1 Swap（简化序列）

```mermaid
sequenceDiagram
    participant User
    participant Router
    participant Vault
    participant Price as VaultPriceFeed

    User->>Router: swap(path, amountIn, minOut, receiver)
    Router->>Vault: 转入 tokenIn
    Router->>Vault: swap 内部逻辑
    Vault->>Price: getPrice 代币价格
    Vault->>Vault: 扣费、更新 pool/usdbAmounts
    Vault->>User: 转出 tokenOut
```



要点：swap 会更新 `poolAmounts`、`usdbAmounts`（在代币间「移动」负债表征），并收取 **swapFeeBasisPoints / stableSwapFeeBasisPoints** 等（由 `vaultUtils` 参与计算）。

### 5.2 加减仓（直接调用与 PositionRouter）

- **Router** 路径：用户授权 Router，代币进 Vault，调用 `increasePosition` / `decreasePosition`。
- **PositionRouter** 路径：用户创建请求并付 **executionFee**；keeper 在满足 **minBlockDelay / acceptablePrice** 等条件下调用 Vault 执行。

加减仓前往往会 `**updateCumulativeFundingRate`**，再按指数价格更新仓位与 `reserveAmount`、`guaranteedUsd` 等。

### 5.3 清算与 `validateLiquidation` 返回值

`[VaultUtils.validateLiquidation](contracts/core/VaultUtils.sol)` 返回 `(liquidationState, marginFees)`：

- `**liquidationState == 0`**：当前**不可清算**。
- **非 0**：可触发清算相关路径；其中 `**liquidationState == 2`** 在 `[Vault.liquidatePosition](contracts/core/Vault.sol)` 中有特殊处理：**杠杆过高但仍有抵押**时，**不直接全清**，而是对用户执行 `**decreasePosition` 减至合规**（注释说明 *max leverage exceeded*）。

主要判定直觉：

1. **亏损超过抵押**（`!hasProfit && collateral < delta`）→ 可清算（返回 1）。
2. **剩余抵押不足以付资金费+仓位费** → 可清算（返回 1，费用可能 cap 到剩余抵押）。
3. **剩余抵押不足以覆盖清算费加成** → 可清算（返回 1）。
4. `**remainingCollateral * maxLeverage < size * BASIS_POINTS`** → **杠杆超过上限**（返回 **2**），可能走减仓而非经典清算。

清算时 Vault 会暂时 `**includeAmmPrice = false`**，注释写明用于**降低被 AMM 价格操纵的清算**风险。

### 5.4 资金费（Funding）

- `[getNextFundingRate](contracts/core/Vault.sol)` 与 `**reservedAmounts`、`poolAmounts`** 相关：利用率越高，**资金费累积**越快（具体公式见合约；`fundingInterval` 为更新周期）。
- 持仓费用与 `**cumulativeFundingRates` 与 `entryFundingRate` 差**相关（在 VaultUtils 的 `getFundingFee` 中体现）。

---

## 6. 预言机与风控参数（`VaultPriceFeed` + `oracle/`）

- `[VaultPriceFeed.sol](contracts/core/VaultPriceFeed.sol)`：  
  - **主价格**（如 Chainlink）与 **次价格**（`secondaryPriceFeed`，常为 Fast 类）可选启用；  
  - **spreadBasisPoints、strictStableTokens、adjustment**（有频率与幅度上限）等，用于限制异常价与稳定币偏离。
- `[FastPriceFeed.sol](contracts/oracle/FastPriceFeed.sol)`：打包 **refPrice、时间、cumulative delta** 等，便于在限定条件下快速更新并与 Chainlink 对齐。

**面试表达**：预言机方案**不能**在合约层「完全消除」延迟与操纵风险；本仓库通过 **多空不对称取价、清算时关闭 AMM 价、点差与双源、治理参数** 等组合做**风险缓释**，需与运维（签名者、更新频率）结合理解。

---

## 7. 代币与经济外围

### 7.1 USDB

- `[USDB.sol](contracts/tokens/USDB.sol)`：`mint` / `burn` **仅 vaults 映射为 true 的地址**（通常 Vault）可调用，保证负债代币发行权受控。

### 7.2 BLP 与 BlpManager

- `[BlpManager.sol](contracts/core/BlpManager.sol)`：`addLiquidity` / `removeLiquidity`，与 Vault 的 AUM、铸销 BLP、**cooldownDuration**（冷却）、`lastAddedAt` 等配合；支持 **inPrivateMode** 与 **handler** 代为操作（机构或路由）。

### 7.3 BlpToken（reward 目录）

- `[contracts/reward/BlpToken.sol](contracts/reward/BlpToken.sol)` 文件后部为 **BLP ERC20**：`isMinter` 控制铸造销毁，**转账冷却**（`lastAddedAt` + `cooldownDuration`）等。注意该文件与前述 **0.6.12** 主树混用版本，部署与编译需按实际工具链处理。

### 7.4 Reward / Staking

- **RewardTracker / RewardDistributor / RewardRouter**：手续费或激励代币的分发与质押；**Vester**：线性释放 es 类代币。面试回答：**职责是激励与锁仓，不改变 Vault 核心记账公理**，但会影响用户实际收益与代币流向。

### 7.5 ReferralStorage

- `[ReferralStorage.sol](contracts/referrals/ReferralStorage.sol)`：**tier**（总返佣比例、折扣与返佣分配比例）、`codeOwners`、`traderReferralCodes`；**仅 handler** 可写部分映射，由路由或上层在成交时结算推荐关系。

---

## 8. 治理与时间锁

- `[contracts/peripherals/Timelock.sol](contracts/peripherals/Timelock.sol)`、`[BaseTimelock.sol](contracts/peripherals/BaseTimelock.sol)`、`[PriceFeedTimelock.sol](contracts/peripherals/PriceFeedTimelock.sol)` 等：对敏感操作采用 **延迟执行**，给用户与监控退出时间窗口。面试点：**多签 + Timelock** 是运维去信任化的常见组合，但**治理仍可能被劫持**，需社会层与权限最小化配合。

---

## 9. 与 GMX V1 类系统的对比（面试口述）

- **相似**：单 Vault、GLP 类份额、Oracle 定价、Router、PositionRouter、资金费、推荐返佣等模块划分。
- **差异**：以本仓库为准——代币名为 **USDB/BLP**，参数与开关（如 `includeAmmPrice`、`useSwapPricing`）及具体费率以部署配置为准；**不要背诵他项目数值**。

---

## 10. 面试题速查（简答指针）

以下每题可用 **1～3 句**展开，并结合上文章节与标注文件深入。

### 架构与产品

1. **这个协议解决什么问题？** → 链上永续/现货流动性池，Oracle 定价，单 Vault 记账。见1～2
2. **和 Uniswap 有什么区别？** → 定价机制与池子角色不同；见3.1
3. **用户典型路径有哪些？** → Router 直接交易；PositionRouter 限价/延迟执行；BlpManager 提供流动性。见2、5
4. **BLP 与 USDB 分别代表什么？** → 份额 vs 负债/记账稳定币。见1、7
5. **为什么要 PositionRouter？** → 两阶段与 keeper、价格约束。见3.4
6. **插件有什么用？** → 授权第三方合约代操作，可组合。见3.3

### Vault 账务

1. `**poolAmounts` 和 `tokenBalances` 差异？** → 总余额 vs 可参与池子业务的量。见4.2
2. `**reservedAmounts` 为什么存在？** → 为杠杆预留，避免被 swap 占用。见4.2
3. `**bufferAmounts` 用途？** → 保留最小流动性缓冲。见4.2
4. `**usdbAmounts` 含义？** → 按代币维度 USDB 相关负债记账。见4.2
5. `**guaranteedUsd` 是什么？** → 多头担保美元估计，用于赎回等；极端行情可能偏离。见4.2
6. **仓位如何唯一标识？** → `getPositionKey` 四元组哈希。见4.1

### 定价与成交

1. **为何开多用 `getMaxPrice`？** → 对用户更不利的一侧，保守成交。见4.4
2. `**includeAmmPrice` 在清算时为何关闭？** → 降低 AMM 价操纵清算的风险。见5.3
3. `**getMaxPrice` / `getMinPrice` 从哪来？** → `VaultPriceFeed.getPrice`。见4.4、6

### 清算与杠杆

1. **清算入口在哪？** → `Vault.liquidatePosition`。见5.3
2. `**validateLiquidation` 返回 0 是什么意思？** → 不可清算。见5.3
3. **返回 2 代表什么？** → 超杠杆；Vault 可能走减仓而非全清。见5.3
4. **哪些情况会 `losses exceed collateral`？** → 亏损大于抵押（视图里 `!hasProfit && collateral < delta`）。见5.3
5. `**liquidationFeeUsd` 谁拿？** → `liquidatePosition` 中 `_feeReceiver`。见5.3

### 资金费

1. **资金费与什么变量有关？** → `cumulativeFundingRates` 与 `entryFundingRate` 差、`size` 等。见5.4
2. `**getNextFundingRate` 直觉？** → 与利用率（reserved/pool）及间隔有关。见5.4
3. **为何加减仓前要 update funding？** → 先结清累计资金费再改仓位。见5.2

### 预言机安全

1. **主价与次价冲突怎么办？** → 依赖 `VaultPriceFeed` 配置（样本空间、favorPrimary、spread 阈值等）。见6
2. **稳定币价格为何可能被 cap？** → `strictStableTokens` 等限制脱锚幅度。见6

### 外围模块

1. **ShortsTracker 干嘛的？** → 辅助维护全局空头均价等，handler 更新。见4.3
2. **ReferralStorage 谁可以改用户推荐关系？** → 主要是 handler 路径与治理配置。见7.5
3. **BlpManager 的 cooldown 目的？** → 限制频繁进出流动性。见7.2
4. **Reward 模块会改 Vault 仓位公式吗？** → 一般不改变核心公理，是激励层。见7.4

### 治理

1. **Timelock 的意义？** → 延迟敏感操作生效。见8

### 对比与开放问题

1. **与订单簿 DEX 区别？** → 本仓库还有 `[OrderBook.sol](contracts/core/OrderBook.sol)` 类限价逻辑，与纯 AMM 不同；面试可答「混合：Oracle 池 + 订单簿扩展」。
2. **单 Vault 最大风险？** → 集中升级与参数错误、重入与预言机依赖（需结合具体审计）。见3.2
3. **如何向面试官展示你读过代码？** → 主动画 Vault 状态机、背 `validateLiquidation` 分支、讲清算时 `includeAmmPrice`。见5.3

### 补充：账务与仓位（34～42）

1. `**realisedPnl` 在结构体里起什么作用？** → 记录已实现盈亏相关状态，平仓/清算时与事件一起体现（参见 `Position` 与 `ClosePosition` 事件）。见4.1
2. `**reserveAmount` 是什么？** → 为仓位预留的代币数量，清算时 `_decreaseReservedAmount`。见4.2、Vault `liquidatePosition`
3. **同一用户能否对同一 index 同时持有多个独立多头？** → 不能，键由抵押品+指数+方向唯一确定；换抵押品即新键。见4.1
4. `**globalShortSizes` 用途？** → 跟踪指数代币上空头总名义规模，用于全局风险与 ShortsTracker 等。见4.3
5. `**maxGlobalShortSizes` 可能限制什么？** → 限制某标的空头总量，降低池子对单边空头敞口。Vault 映射
6. `**feeReserves` 与 `marginFeeBasisPoints` 关系？** → 费用从用户侧计算后进 `feeReserves`；费率由 Vault 参数与 VaultUtils 公式共同决定。见5.3、VaultUtils
7. `**minProfitTime` 与 `minProfitBasisPoints` 配合防什么？** → 在 `getDelta` 相关逻辑中，持仓未满 `minProfitTime` 时仍要求最小盈利比例，减少刚开仓即被「按盈利结算」的短线操纵空间（见 Vault 内注释）。Vault
8. `**hasDynamicFees` 打开意味着什么？** → 动态费率开关，具体曲线在 `vaultUtils` / Vault 相关调用中。Vault
9. `**useSwapPricing` 与 `includeAmmPrice` 差异？** → 不同价格路径开关；清算时关闭 AMM 分量。见5.3、Vault `getMinPrice`

### 路由与权限（43～48）

1. `**onlyRouter` 或路由校验如何工作？** → `_validateRouter` 检查 `msg.sender` 是否为 router 或 `approvedRouters`。Vault
2. `**isManager` / `inManagerMode` 用途？** → 管理/私有模式限制仅 manager 可加减仓等。Vault
3. `**isLiquidator` 与 `inPrivateLiquidationMode`？** → 私有清算模式下仅 liquidator 可清算。Vault `liquidatePosition`
4. `**isSwapEnabled` / `isLeverageEnabled`？** → 全局暂停 swap 或杠杆的开关。Vault
5. **Router 的 `pluginTransfer` 为何安全？** → 需用户事先 `approvePlugin` 且插件在白名单 `plugins`。见3.3
6. **WETH 相关 `receive()` 为何限制 sender？** → 仅允许 WETH 合约向 Router 打 ETH，防随意触发。Router

### 资金费与参数（49～52）

1. `**fundingInterval` 典型作用？** → 资金费更新对齐的时间周期。见5.4
2. `**fundingRateFactor` 与 `stableFundingRateFactor` 区别？** → 稳定币与非稳定币使用不同因子。Vault `getNextFundingRate`
3. `**FUNDING_RATE_PRECISION` 用途？** → 资金费率计算精度缩放。Vault 常量
4. `**entryFundingRate` 为何在仓位里快照？** → 计算持仓期间累计资金费差。VaultUtils `getFundingFee`

### 预言机与价格（53～56）

1. `**priceSampleSpace` 是什么？** → VaultPriceFeed 中采样次数类配置，用于平滑或验证。VaultPriceFeed
2. `**spreadThresholdBasisPoints` 用途？** → 主/次价分歧超阈值时的处理与风控。VaultPriceFeed
3. `**setAdjustment` 为何限制频率？** → `MAX_ADJUSTMENT_INTERVAL` 防治理频繁改价。VaultPriceFeed
4. **FastPriceFeed 里 `priceDuration` 类参数意义？** → 价格有效期与过时拒绝策略。FastPriceFeed

### BLP / 流动性（57～59）

1. `**aumAddition` / `aumDeduction` 是什么？** → BlpManager 对 AUM 的人为微调项，影响铸赎（治理慎用）。BlpManager
2. `**inPrivateMode` 下谁能加流动性？** → 仅通过 `addLiquidityForAccount` 的 handler。BlpManager
3. **BLP 转账冷却在 Token 层还是 Manager 层？** → BlpToken 合约层 `lastAddedAt`；Manager 也有 `lastAddedAt` 记录，需结合部署区分。见7.3

### Referral 与治理（60～62）

1. `**referrerDiscountShares` 与 tier 关系？** → 可覆盖默认 tier 的折扣分配。ReferralStorage
2. `**SetCodeOwner` 与 `RegisterCode` 区别？** → 注册推荐码与变更归属事件不同。ReferralStorage 事件
3. **治理如何改 Vault 参数？** → 通常通过 Timelock 调用 Vault `set`*（具体以部署为准）。见8

### 开放与对比（63～68）

1. **重入防护在哪？** → Vault、BlpManager 等使用 `ReentrancyGuard` / `nonReentrant`。
2. **为何用 0.6.12？** → 项目历史选择；新版本需升级策略。见0
3. **若面试问「你会先审计哪里」？** → Vault 资金流入流出、`decreasePosition` 分支、清算与 `validateLiquidation` 一致性、预言机接口。
4. **订单簿 OrderBook 与 Router 关系？** → 均为入口，最终调 Vault；细节读 `OrderBook.sol`。见2
5. **错误码 `VaultErrorController` 用途？** → 统一错误消息映射，便于前端与监控。contracts/core
6. **Reader 合约用途？** → 只读聚合多合约状态，减少链下多次 `eth_call`。peripherals

---

## 11. 扩展阅读顺序建议

1. `[Vault.sol](contracts/core/Vault.sol)`：`Position` 结构、`getPositionKey`、`increasePosition`、`decreasePosition`、`liquidatePosition`、`getNextFundingRate`。
2. `[VaultUtils.sol](contracts/core/VaultUtils.sol)`：`validateLiquidation`、`getFundingFee`、`getPositionFee`。
3. `[Router.sol](contracts/core/Router.sol)` 与 `[PositionRouter.sol](contracts/core/PositionRouter.sol)`：入口与 keeper 流程。
4. `[VaultPriceFeed.sol](contracts/core/VaultPriceFeed.sol)` + `[oracle/PriceFeed.sol](contracts/oracle/PriceFeed.sol)` + `[oracle/FastPriceFeed.sol](contracts/oracle/FastPriceFeed.sol)`。
5. `[BlpManager.sol](contracts/core/BlpManager.sol)`、`[USDB.sol](contracts/tokens/USDB.sol)`。
6. `[reward/RewardRouter.sol](contracts/reward/RewardRouter.sol)`（按需跳读）、`[referrals/ReferralStorage.sol](contracts/referrals/ReferralStorage.sol)`。

---

*文档生成自仓库当前结构；参数默认值与部署地址以链上实例为准。*