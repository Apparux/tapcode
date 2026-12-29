# 参与贡献 Tap-Code

感谢你关注并参与改进 Tap-Code。本文件说明当前的开发与同步模式、提交流程、许可条款以及基本的本地验证方法。

## 开发模式与仓库同步

- 目前 Tap-Code 的日常开发与集成测试在内部仓库进行；公开仓库 `tapaixx/Tap-Code` 随公开发布版本逐笔同步公开改动，保留每笔提交的原作者署名与历史记录。
- 欢迎在公开仓库提交 Issue（缺陷报告、功能建议、文档勘误）与 Pull Request。

## Pull Request 处理流程

1. 提交 PR 前请先在本地运行与改动相关的构建与测试，确保静态检查与测试通过。
2. 维护者审查 PR 并确认通过后，会在公开仓库合并原 PR，并将改动移回内部仓库同步验证；后续同步不会重复覆盖已合并的社区提交，原贡献者的提交记录与署名均完整保留。
3. 如需在合入前或合入后进行调整，维护者会在 PR 中说明。
4. 改动随下一次公开发布版本一并发布。

## 贡献许可

- 本项目采用 **Apache License 2.0** 授权（见根目录 `LICENSE`）。
- 除非另有书面协议，任何有意提交至本项目的贡献均依据 `LICENSE` 第 5 条（Submission of Contributions）以 Apache License 2.0 授权，不附加其他限制条件。
- 如贡献引入新的第三方源码、字型、图标或依赖套件，请一并说明其来源与许可协议，并同步核对 `THIRD_PARTY_LICENSES.md`。

## 基本构建与测试命令

详细的工具版本与跨平台构建步骤见 [从源码构建](docs/building.md)。常用本地验证命令如下：

```bash
# 1. 共用标注脚本与默认插件
npm ci
npm run build
npm test
node scripts/ext-check.mjs

# 2. 执行内核（Rust）
cargo test --manifest-path server/Cargo.toml

# 3. Flutter 客户端（SDK 版本见 app/sdk-version.env）
cd app
flutter pub get
flutter analyze
flutter test
cd ..
bash app/build-web.sh --fast
```

> 说明：`package.json` 中的 `test:deploy`、`test:release` 与 `test:public-source` 为维护者专用内部校验脚本，公开仓库不包含对应测试文件，贡献者提交 PR 时只需运行上述公开构建与测试命令。

## 代码与文档规范

- 面向用户的界面文案与公开文档使用平实、清晰的简体中文书面语，避免口语词与内部术语。
- 提交说明、注释与测试代码中不得写入个人路径、内网主机名称、真实凭据、令牌或个人隐私信息。

## 安全漏洞回报

- 请勿在公开的 Issue 或 Pull Request 中披露尚未修复的安全漏洞。
- 请通过 GitHub 的[私密漏洞报告](https://github.com/tapaixx/Tap-Code/security/advisories/new)提交，内容仅维护者与报告者可见，详见 [安全政策](SECURITY.md)。
