# StyleLoom（画风织机）

StyleLoom 是一款 AI 绘画素材管理工具。把参考图、画师串、正负提示词和模型参数放在同一张卡片里，在画册中查找、比较和复用。

## 下载

在 [Releases](https://github.com/ZZZdragondYNGPHX/StyleLoom/releases) 下载对应版本。安装包附有 SHA-256 校验文件。

- **Windows x64** · 解压 `StyleLoom-windows-x64.zip`，运行 `styleloom_app.exe`。
- **Android** · 安装 `StyleLoom-android-release.apk`，支持 `arm64-v8a` 和 `x86_64`。

## 功能

- **画册与视觉发现** · 按模型保存配方和预览图，快速复制提示词。支持 OKLab 本地视觉画风 DNA（5 色主色谱 + 6 维画风雷达），可按暖/冷/低饱和/明亮/深暗氛围、目标色板或外部无元数据图片检索画册，并独创**「找平替画师串」**（发现视觉氛围极近、但画师重合度极低的替代组合）。
- **织机实验室** · 将收藏库升级为个人画风创作与实验工作台：
  - **画风炼金**：多卡能量守恒按比例杂交（二次投影防权重爆炸）、语义分层移植（如取 A 的画师 + B 的光影）与核心画师锁定；
  - **双卡对照**：跨卡片 A/B 拉帘视觉对比 + 结构化词元/参数 Diff + 加权画师相似度 + 勾选差异织入派生新卡；
  - **消融与盲盒**：一键生成画师 Leave-One-Out 消融实验（直接 / 预算保持）、单画师权重阶梯、底模参数扫描与基于 SHA-256 的可复现画师盲盒；
  - **画师图谱**：跨卡片及嵌套积木统计全库画师频次与权重分布，基于贝叶斯收缩 Lift 挖掘黄金搭档并反查关联卡片；
  - **批量原图考古**：一次拖入多张图片或扫描整个历史出图目录，按画师组合与模型聚类，自动挖出同模型同种子的**严格单变量对照样本对**与 6 维视觉变化 ΔDNA。
- **实时体检与血缘溯源** · 编辑画师串时实时计算有效画师集中度（HHI $N_{eff}$），检测跨积木重复画师、单一画师权重吞噬、内置 Quality Tags 重叠、正负词冲突、互斥美学词、V3 括号离散误差与参数超区间，支持一键安全修复；跨底模克隆、炼金杂交与消融派生自动记录多父配方血缘。
- **底模参数** · 支持 NovelAI（V3 / V4.5 / V5）、ComfyUI（Anima / MOSS / Illustrious / NoobAI / Lumina2 / Chroma）与 WebUI / Forge 等内置模型模板及自定义参数。点击 NovelAI 的 `Prompt Guidance` 或 `Guidance Rescale` 数字即可输入精确值，拖动 `Guidance Rescale` 滑块时每格调整 `0.1`。
- **采样器与噪声调度器** · 新卡片默认留空。按分享内容分别开启，可选用预置项，也可通过「自定义」添加名称，在本机其他卡片中复用。
- **提示词积木** · 将常用提示词保存为可复用积木，在卡片中组合、排序、调权和打散，实时显示被多少张卡片直接或嵌套引用，也可切换到纯文本编辑或按目标平台的语法复制。
- **原图透镜** · 在本地查看图片里保存的生成参数。支持 PNG 文本及 Stealth 元数据、WebUI EXIF 和 ComfyUI 工作流 JSON。桌面拖入单图进入透镜，一次拖入多图自动进入「原图考古」批量分析；Android 支持系统分享菜单直接打开。
- **备份与同步** · 用 `.slpack` 文件备份或迁移全部或选中的卡片，也可通过 WebDAV 在设备间增量同步（完全向后兼容 `format_version: 1`）。

## 从源码构建

界面位于 `app/`，Rust 核心位于 `rust/`。项目使用 Flutter 3.50.0 和 Rust stable。

### Windows

准备 Visual Studio 的「使用 C++ 的桌面开发」工作负载、Rust MSVC 工具链和 Flutter，然后在仓库根目录运行。

```powershell
powershell -ExecutionPolicy Bypass -File scripts\build-windows.ps1
```

便携包输出到 `dist/StyleLoom-windows-x64.zip`。本地调试可在 `app/` 下运行 `flutter run -d windows`。

### Android

在 Linux 上准备 Flutter、Rust、JDK 21、Android SDK 和 NDK 28.2.13676358，然后在仓库根目录运行。

```bash
bash scripts/build-android.sh
```

安装包输出到 `dist/StyleLoom-android-release.apk`。默认使用调试签名。使用自己的签名时，设置 `STYLELOOM_KEYSTORE_PATH`、`STYLELOOM_KEYSTORE_PASSWORD`、`STYLELOOM_KEY_ALIAS` 和 `STYLELOOM_KEY_PASSWORD`。

### 测试

```bash
cargo test --locked --manifest-path rust/Cargo.toml
```

在 Linux 上运行 Flutter 测试前，先构建 Rust 动态库。

```bash
cargo build --locked --release --manifest-path rust/Cargo.toml
cd app
flutter analyze
flutter test
```
