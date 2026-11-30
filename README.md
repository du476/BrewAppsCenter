# BrewAppsCenter

原生 macOS（Swift 6 + SwiftUI）多硬盘 Homebrew 软件资产盘点、路径防串盘固化与无损跨盘迁移工具。

## 核心特性

1. **双层极速软件与磁盘盘点**：
   - 穿透软链（如 `/Applications/SSD-Apps` -> `/Volumes/SSD/Applications`）识别每款 Cask 与 Formula 实际所在的物理磁盘（内置系统盘 vs 外接 SSD）及逻辑安装库；
   - 支持**外接硬盘拔出（离线）状态自动推导**，未插盘时依然完整展示外接盘软件清单；
   - 顶部实时展示各磁盘剩余空间与 Brew 软件总占用量。
2. **WailBrew / CaskHub 更新防串盘体检与一键固化**：
   - 自动检测 `.metadata/config.json` 中缺失 `explicit.appdir`（仅记录在 `env` 或隐式默认）的漂移风险应用，无需搬移文件即可一键固化。
3. **8 步原子事务级双向无损迁移**：
   - 支持标准 `.app` 型 Cask 在内置盘与外接 SSD 安装库间单选或批量互迁；
   - 基于 `/usr/bin/ditto` 完整保留代码签名、Quarantine 等全部扩展属性，用户 `~/Library` 数据 100% 不受影响；
   - 同步改写 `config.json`、`Caskroom` 回指软链、`/opt/homebrew/{bin,share,etc}` 子制品软链及 `INSTALL_RECEIPT.json`，并通过 `HOMEBREW_NO_AUTO_UPDATE=1 brew info --json=v2 --cask` 离线权威校验；
   - 内置持久化事务日志（`MigrationJournal`），任意异常自动回滚，源应用零损毁。
4. **外接安装库与软链桥管理**：
   - 支持添加新的外接盘应用目录并默认自动在 `/Applications/` 下建立软链桥，兼顾访达/启动器检索与未来换盘无感切换。

## 编译、测试与打包

```bash
# 运行全部单元测试与本机只读扫描校验
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

# 一键编译打包签名生成 dist/BrewAppsCenter.app
./Scripts/build_app.sh
```

打包完成后可直接双击打开 `dist/BrewAppsCenter.app`，或将其拖入 `/Applications`（或 `/Applications/SSD-Apps`）日常使用。首次执行从 `/Applications` 移出旧包时，请按系统提示在「系统设置 -> 隐私与安全性 -> App 管理」中开启 `BrewAppsCenter` 权限。
