# Maple Mono 构建与选择

配置源为 [config.json](../config.json)；随包使用说明为 [README](../README.md)。构建流水线 `.github/workflows/build-font.yml` 克隆上游 v7、Python 3.11，编译四种 TTF 并发布到 assets 分支。这里不存字体产物。

## 职责与受控边界

- 仅公开仓库的 `main`（`github.ref == 'refs/heads/main'`，对 `push` 与 `workflow_dispatch` 的 `build`/`deploy` Job 均生效）可构建并发布字体包；推送仅在 `config.json`、随包 README 或构建工作流本身变更时触发，另可通过 `workflow_dispatch` 在 `main` 上手动全量重编。
- 每轮构建使用触发提交。写入 `assets` 的构建串行执行，不取消运行中的构建，最多允许 100 个等待项。强推前再次读取公开 `main`，比较上述三个输入；若已变化则跳过发布并保留现有 ZIP，无关文件改动不阻断发布。无法读取或比较时失败，不推送。检查和推送不是跨分支原子操作：检查之后的新变更由后续构建处理。每次发布仍将 `assets` 更新为仅含当前 ZIP 的单一根提交。

## 核心机制与失败模型

克隆 [Maple Font](https://github.com/subframe7536/maple-font) 的对应版本，将字体对象根目录的 `config.json` 覆盖至上游根目录后执行：

```bash
# 1. 安装构建依赖
pip install -r requirements.txt

# 2. 触发自编译构建 (锁定 Regular / Bold / Italic / BoldItalic 核心工态字重)
python build.py \
  --cn \
  --cn-wenyuan \
  --nf \
  --nf-mono \
  --no-liga \
  --no-hinted \
  --ttf-only \
  --least-styles
```

打包只包含精确四字重 CN TTF（`MapleMonoNL-NFMono-CN-{Regular,Bold,Italic,BoldItalic}.ttf`，零重名冲突、缺字重或多余字体立即阻断）、config.json 和随包 README；不打包本开发说明。修改配置、构建参数和触发路径须同步核验；若交付路径变化，同时核对公开下载引用及实际调用者，发布另行授权。`desktop/apps/terminal/terminal.ps1` 检查系统字体，缺失时下载 assets 分支 zip，在临时目录解包安装，再将名称写入 Terminal 配置。

## 关键取舍

| 对象 | 选择与理由 |
| :--- | :--- |
| 连字 | 关闭，保留代码符号逐字形态；不选将多个符号合成视觉字形的风格 |
| 中文基字 | 文渊静态基字，目标是所需全角字符覆盖及编辑器度量一致；具体缺字／换行行为仍须对应版本字体和编辑器复验 |
| 中文宽度 | cn.narrow=false，维持中西文 2:1 目标；不选窄中文，不据此承诺所有终端分类与排版一致 |
| Nerd Font | mono=true、propo=false，优先单列图标；不选变宽图标，实际终端列宽仍需测试 |
| Hinting | 中文和西文均关闭，偏向目标高分屏渲染风格；不将体积、低分屏清晰度或 DirectWrite 表现作通用保证 |
| 字重 | Regular／Bold／Italic／BoldItalic，限制交付体积，不生成无需求样式 |

`feature_freeze` 中启用 `cv01`（规整符号）、`cv34/35/36`（斜体风格）、`cv61`（直尾标点）；`cv04`、`cv09/10`、`cv42/43` 保持 `ignore`，不将 l 底座和 7/Z 横线固化为默认。`cv96`（全角引号）、`cv97`（全角省略号）、`cv98`（全角破折号）也保持 `ignore`，不强制全角；`cv99=disable` 移除该居中标点特性。`ignore` 仅表示不冻结、不删除，应用仍可显式启用保留的特性，不等于从字体中禁用。精确值以 `config.json` 为准，不再复制所有默认项。

特性语义依据 Maple Font v7 的[构建 schema](https://github.com/subframe7536/maple-font/blob/5ee93150fbafe59dc805c2f64ad879fd14c3ce78/source/schema.json)与[冻结实现](https://github.com/subframe7536/maple-font/blob/5ee93150fbafe59dc805c2f64ad879fd14c3ce78/source/py/freeze.py)。链接固定核验提交，不代表 CI 的 v7 引用已固定至该提交。

## 验证与伴生测试

联网构建及 assets 分支发布不属于默认离线检查；需实际重开终端并核验中文、ASCII、图标、斜体和所用字号的字宽／换行。

编辑器验收包含全角 `ｍ`（U+FF4D）与长中文自动换行；[VS Code 1.144.0 的测量实现](https://github.com/microsoft/vscode/blob/1.144.0/src/vs/editor/browser/config/fontMeasurements.ts)使用该字符测量全角宽度。终端验收包含 `“a`、`…a`、`—a` 的字符衔接，并记录应用、字体版本和特性设置（复验样本，未比对产物 cmap）。
