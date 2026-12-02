# 营销素材

## App Store 截图

海报源文件位于 `src/`（静态 HTML/CSS 复刻应用界面），`AppStoreScreenshots/render.sh` 用无头 Chrome 将其截图为宣传图。支持简体中文、繁体中文、英文三种语言，每种 4 张（GitOK 仅有 Mac 端）：

1. `01-projects` 项目工作台（多项目 + Git 状态总览）
2. `02-commit` 规范提交（类型 / emoji / 共同作者）
3. `03-diff` 变更对比（逐文件逐行 diff）
4. `04-toolkit` 横幅与图标生成

### 输出目录与尺寸

| 目录 | 平台 | 尺寸 | App Store Connect 槽位 |
| --- | --- | --- | --- |
| `mac-<lang>/` | Mac | 2880 × 1800 | macOS |

`<lang>` 为 `hans`、`hant`、`en` 之一。

页面按 960 × 600 CSS 画布排版，渲染时以 3× 缩放输出 2880 × 1800。输出目录已加入 `.gitignore`，需要时本地渲染。

### 渲染

```sh
cd Marketing/AppStoreScreenshots
./render.sh
```

依赖 Google Chrome。

## 界面语言与内容语言

三种语言版本的界面文案（标签栏、仓库信息、提交按钮等）按语言本地化，存放在 `src/shared/poster.js` 的 `PACKS`，繁体用词与应用内 zh-Hant 资源一致（儲存庫、專案、圖示等）；commit message 等仓库内容保持英文原文，与真实仓库习惯一致。

应用内的 zh-HK / zh-TW 变体仅影响运行时文案；商店文案以 zh-Hant 覆盖台湾与香港 storefront。

## 源文件（`src/`）

- `src/<lang>/mac/` — 各语言的页面
- `src/shared/poster.css` — 共用海报样式（Mac 画布 + 窗口外壳 + 四种视图的界面部件）
- `src/shared/poster.js` — 界面 HTML 模拟器；界面文案按语言存放在 `PACKS`，支持 projects / commit / diff / toolkit 四种视图
- `src/readme/` — README 头图页面（`en.html`、`zh.html`）
- `src/shared/readme.css` — README 头图样式（1400 × 700 画布）
- `src/assets/gitok-icon.png` — 应用图标（品牌行与图标生成演示）

新增一张海报：在各语言的 `src/<lang>/mac/` 下添加同名 HTML，并把文件名加进 `render.sh` 的 `posters` 数组。

## README 插图

README 头图复用海报的界面模拟器（`renderGitOK`），由 `ReadmeImages/render.sh` 渲染到仓库的 `docs/` 目录：

| 源文件 | 输出 | 引用位置 |
| --- | --- | --- |
| `src/readme/en.html` | `../docs/hero-en.webp` | `README.md` |
| `src/readme/zh.html` | `../docs/hero-zh.webp` | `README-zh.md` |

页面按 1400 × 700 CSS 画布排版，渲染时以 2× 缩放截图为 2800 × 1400 的 PNG，再转码为 WebP（`cwebp -q 90`，缺失时回退 `sips`）。

```sh
cd Marketing/ReadmeImages
./render.sh
```

依赖 Google Chrome。

## App Store 元数据

`AppStoreMetadata/` 存放各语言的商店文案（名称、副标题、关键词、宣传文本、描述），三种语言各一份：[zh-Hans.md](AppStoreMetadata/zh-Hans.md)、[zh-Hant.md](AppStoreMetadata/zh-Hant.md)、[en.md](AppStoreMetadata/en.md)。
