# BrewAppsCenter 正式实施文档（已定稿）

> **已锁定核心技术决策**
> 1. **开发技术栈**：**原生 Swift 6 + SwiftUI**（macOS 14.0+，非沙盒模式 `App Sandbox = NO`），产物体积 `< 5 MB`，原生接入 macOS 磁盘挂载通知与高清应用图标。
> 2. **外接盘路径模式**：默认采用 **软链桥模式（Symlink Bridge）**（直接复用本机 `/Applications/SSD-Apps` -> `/Volumes/SSD/Applications`，新增外接库自动在 `/Applications/` 创建软链桥；设置中保留切换直接物理路径的高级选项，扫描层对两种路径 100% 透明兼容）。
> 3. **产品功能边界**：**专注「全量跨盘资产盘点 + 路径防串盘固化 + Cask 双向无损迁移」**，**不做软件包版本更新功能**（所有底层校验命令均携带 `HOMEBREW_NO_AUTO_UPDATE=1` 纯本地极速离线运行；日常版本更新继续无缝交由 WailBrew / CaskHub 处理）。

---

## 1. 前期技术调研结论（基于本机环境与 Homebrew 源码实证）

### 1.1 本机存储现状与痛点根源

通过对本机 `/opt/homebrew`（Homebrew `7.0.16`）与挂载卷的只读巡检，当前环境包含 **34 个 Cask 软件包** 与 **38 个 Formula 命令行/依赖包**，横跨内置系统盘（`/System/Volumes/Data`）与外接固态硬盘（`/Volumes/SSD`，通过 `/Applications/SSD-Apps` 软链桥接）。

结合 Homebrew 源码 `cask/config.rb` 与 `cask/upgrade.rb` 排查，确认了 **WailBrew / CaskHub 更新导致软件位置错乱（串盘）的根本原因**：

1. **三层配置优先级**：`/opt/homebrew/Caskroom/<token>/.metadata/config.json` 包含 `default`、`env`、`explicit` 三层字典，读取优先级为 `explicit > env > default`。
2. **升级合并时丢弃 `env`**：执行 `brew upgrade --cask` 时，`upgrade.rb:411` 调用 `new_cask.default_config.merge(old_config)`，而 `config.rb:231` 仅合并保留了 `old_config.explicit`，**完全丢弃了安装时记录的 `env` 字段**！
3. **直接后果与根治手段**：
   - 本机目前有 **4 款外接盘应用**（`visual-studio-code`、`caskhub`、`ice-2`、`tungsten-edge`）的 `explicit` 为空 `{}`，仅靠终端安装时的环境变量记录在 `env` 中。一旦通过桌面启动的 WailBrew（无终端 `.zshrc` 环境变量）点击更新，它们会被**静默搬回系统盘 `/Applications`**。
   - 反之，若在图形化工具中配置了全局 `HOMEBREW_CASK_OPTS`，本机系统盘中 `explicit` 为空的应用（如 `docker-desktop`、`rectangle`、`stats`、`vorssaint` 等）更新时又会被**静默搬往外接 SSD**。
   - **根治手段**：无论软件位于系统盘还是外接 SSD，一律将其所属安装库路径显式锁定至 `.metadata/config.json` 的 **`explicit.appdir`** 中。

### 1.2 Homebrew 四类软件形态与迁移策略矩阵

| 软件类别 | 本机真实案例 | 实际文件落盘位置 | 跨盘迁移策略 | 源码依据与边界说明 |
| :--- | :--- | :--- | :--- | :--- |
| **1. 标准应用型 Cask**<br>(`Artifact::App` / `Moved`) | `visual-studio-code`、`ghostty`、`unity-hub`、`iina`、`wailbrew`、`antigravity` 等 | `.app` 本体位于 `appdir`；`Caskroom/<token>/<ver>/` 内仅为回指软链 | **支持双向无损互迁**<br>（系统盘 ↔ 外接 SSD） | 占桌面软件空间 90%+。同步改写 4 处 Brew 元数据与软链后，软件运行、用户数据与 WailBrew 更新 100% 正常。 |
| **2. 纯二进制 CLI 型 Cask**<br>(`Artifact::Binary` 无 `.app`) | `claude-code` (344MB)、`grok-build` (190MB)、`codex`、`unity-cli` | 存放在 `/opt/homebrew/Caskroom/<token>/<ver>/`，软链至 `/opt/homebrew/bin/` | **盘点展示 + 禁用迁移** | `--appdir` 对其无效；且 `caskroom.rb:26,51` 校验 `!caskroom_path.symlink?`，软链目录会导致 Brew 判定未安装。 |
| **3. 系统安装包型 Cask**<br>(`Artifact::Pkg` / `Installer`) | `tailscale-app`（`.pkg`）及系统扩展/驱动类包 | 由 `sudo installer -pkg -target /` 写入系统盘及 `/var/db/receipts` | **安全锁定（禁止迁移）** | `pkg.rb:79` 硬编码安装至 `/`，常含 System Extension / `LaunchDaemons`，移动会破坏功能与卸载记录。 |
| **4. Formula 命令行与依赖库**<br>(`Cellar` Kegs) | `node`、`go`、`python@3.15`、`oci-cli`、`openssl@4` 等（共 38 个） | `/opt/homebrew/Cellar/<name>/<ver>/`，链接至 `/opt/homebrew/` | **全量盘点 + 多实例识别**<br>（单实例内禁止单包软链） | `formula.rb:2869` 过滤 `rack.symlink?`，且 `keg.rb:222` 强制校验 `realpath == HOMEBREW_CELLAR.realpath`。 |

---

## 2. 功能规格说明

1. **全景软件与存储库盘点**：
   - 纯本地离线极速扫描（`< 50ms` 首屏列出所有 Cask 与 Formula，支持切换“仅主动安装”或“含依赖库”）；
   - 穿透软链（`realpath` + APFS Volume UUID）准确展示每款软件所在的**物理磁盘**与**逻辑安装库**；
   - 支持**外接 SSD 离线（未挂载）推导展示**（通过逐跳解析 `Caskroom` 与 `/Applications/SSD-Apps` 软链链条，拔盘也不丢列表）；
   - 顶部磁盘看板直观展示内置盘与各外接盘的总容量、剩余空间与 Brew 占用量。
2. **存量路径防漂移体检与一键固化**：
   - 自动检出 `.metadata/config.json` 中 `explicit.appdir` 缺失的包，无需搬移文件即可单包/批量固化当前路径，杜绝 WailBrew 更新串盘。
3. **外接安装库与软链桥管理**：
   - 自动发现 `/Applications`、`/Applications/SSD-Apps` 等存量库；新增外接盘安装库时默认在 `/Applications/` 创建软链桥。
4. **事务级双向无损跨盘迁移**：
   - 支持单选与批量队列双向迁移，实时预估可释放的系统盘空间；
   - 对含后台守护服务/自启属性的软件提供稳定性分级提示；
   - 采用 `/usr/bin/ditto` 完整克隆 `.app`（保留代码签名与全部 `xattr`），用户数据位于 `~/Library` 零影响。

---

## 3. 原生 Swift 工程结构与核心规范

### 3.1 工程目录结构

```text
BrewAppsCenter/
├── BrewAppsCenter.xcodeproj/
├── BrewAppsCenter/
│   ├── App/
│   │   ├── BrewAppsCenterApp.swift          # 应用入口与菜单栏配置
│   │   └── AppStore.swift                   # 全局 @Observable 状态中心
│   ├── Models/
│   │   ├── StorageVolume.swift              # 物理卷模型 (UUID、挂载点、内/外置、在线态、容量)
│   │   ├── InstallLibrary.swift             # 安装库模型 (桥接路径、真实物理路径、所属卷)
│   │   ├── BrewPackage.swift                # Cask / Formula 统一模型、可迁移性与健康态枚举
│   │   └── MigrationJournal.swift           # 迁移任务、8 步阶段枚举与崩溃恢复持久化模型
│   ├── Services/
│   │   ├── VolumeMonitorService.swift       # NSWorkspace 热插拔监听 + URLResourceValues 卷解析
│   │   ├── SymlinkResolver.swift            # 逐跳软链解析器（支持离线未挂载外接卷推导）
│   │   ├── LibraryManagerService.swift      # 安装库持久化管理与 /Applications 软链桥创建
│   │   ├── BrewScannerService.swift         # L1 极速文件系统扫描 + L2 异步体积缓存与离线详情补齐
│   │   ├── BrewMetadataRewriter.swift       # config.json / Receipt 无转义斜杠原子读写与回滚
│   │   ├── MigrationEngine.swift            # 8 步原子迁移事务状态机与批量任务队列
│   │   ├── PrivilegedExecutor.swift         # ditto 克隆、codesign 校验、权限检测与按需管理员提权
│   │   └── MacSystemIntegration.swift       # 运行进程检测/优雅退出、lsregister 刷新、Dock 同步
│   ├── Views/
│   │   ├── MainWindowView.swift
│   │   ├── StorageDashboardBar.swift
│   │   ├── SidebarView.swift
│   │   ├── PackageTableView.swift
│   │   ├── PackageInspectorView.swift
│   │   ├── HealthPinningSheet.swift
│   │   ├── MigrationSheetView.swift
│   │   └── LibraryManagerSheet.swift
│   └── Resources/
│       ├── Assets.xcassets/
│       └── BrewAppsCenter.entitlements      # com.apple.security.app-sandbox = false
├── BrewAppsCenterTests/                     # 沙箱模拟 Caskroom 迁移、元数据重写与异常回滚单元测试
└── docs/
    └── IMPLEMENTATION_PLAN.md
```

### 3.2 Homebrew 4 处路径闭环改写规范

1. **`.metadata/config.json`**：使用 `JSONSerialization` 原样保留 `default` 与 `env`，将 `explicit["appdir"]` 设为目标安装库路径（如 `"/Applications/SSD-Apps"` 或 `"/Applications"`），启用 `.withoutEscapingSlashes` 原子覆写。
2. **`Caskroom/<token>/<version>/<AppName>.app`**：重建指向新 `<newAppDir>/<AppName>.app` 的回指符号链接。
3. **关联子制品符号链接（`bin` / `man` / `completions`）**：扫描 `/opt/homebrew/bin`、`share/man`、`share/zsh/site-functions`、`etc/bash_completion.d`、`share/fish/vendor_completions.d`、`share/pwsh/completions`，凡指向旧 `.app` 包内子路径的符号链接一律原子重指到新 `.app` 对应子路径。
4. **`.metadata/INSTALL_RECEIPT.json`（及版本元数据 JSON）**：将 `uninstall_artifacts`（及 `artifacts`）中固化的旧 `.app` 路径前缀替换为新路径，启用 `.withoutEscapingSlashes` 原子覆写。

### 3.3 8 步原子迁移状态机

1. **前置预检**：校验目标盘已挂载且空间充足、非 `pkg` 包、检测进程是否运行（运行中则引导优雅退出）与目录写权限。
2. **持久化日志**：写入 `MigrationJournal`（状态 `cloning`），保障断电/拔盘重启后可自愈清理。
3. **无损克隆**：调用 `/usr/bin/ditto` 复制源 `.app` 至目标安装库 `.<AppName>.app.migrating`。
4. **签名校验与上架**：执行 `codesign --verify` 确认新包签名完好后，原子重命名为 `<AppName>.app`。
5. **元数据与软链切换**：备份原 `.metadata` 与关联软链快照，按 3.2 规范同步改写 4 处路径。
6. **官方 CLI 闭环校验**：执行 `HOMEBREW_NO_AUTO_UPDATE=1 brew info --json=v2 --cask <token>`，确认 Homebrew 官方解析的 `target` 已指向新路径。
7. **清理源盘旧包**：安全删除源位置旧 `<AppName>.app`，标记事务 `completed`。
8. **系统集成刷新**：调用 `lsregister -f` 刷新 LaunchServices 注册表，并检查同步 Dock 栏固定图标路径。
- **异常回滚保证**：步骤 3~6 任一环节失败或取消，自动从快照恢复全部元数据与软链、清理目标盘临时残留，源盘原应用保持 100% 完好。

---

## 4. 分阶段实施路线图

- **阶段一：工程骨架与双层离线扫描引擎**（Xcode 工程搭建、物理卷/软链桥解析、离线外接盘感知、全量 Cask/Formula 盘点主界面）
- **阶段二：路径健康体检与安装库管理**（`explicit.appdir` 漂移检测与一键固化、外接盘软链桥创建向导、元数据改写单元测试）
- **阶段三：8 步事务级无损迁移引擎**（持久化事务日志、`ditto` 克隆、签名校验、4 处 Brew 路径重写、离线 `brew info` 校验、自动回滚与 `lsregister` 刷新）
- **阶段四：批量迁移队列、热插拔监听与体验打磨**（多选批量迁移、外接盘插拔实时刷新、Dock 图标同步与全流程测试验收）
