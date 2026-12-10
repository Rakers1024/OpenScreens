# 仓库工作约定

- 本机仅用于阅读和修改代码、检查 Git 差异、提交及推送。禁止在本机启动应用、编译、运行测试或打包。依赖解析、编译、测试、打包和发布全部由 GitHub Actions 完成。
- 只构建并发布两个产物：支持 macOS 15.0 及以上的 Apple Silicon（arm64）DMG，以及支持 iOS / iPadOS 17.0 及以上的 arm64 真机 IPA。其他平台和架构无需构建或发布。
- 应用、Swift Package 和依赖都必须满足最低系统版本。优先用旧系统支持的 API 替换新 API；没有等效替代且无法在最低版本运行的功能可以移除。
- GitHub Actions 应缓存 SwiftPM 依赖、编译中间产物，并按工具链、架构和依赖版本区分缓存。改动后提交并推送，查看 Actions 日志，修复失败直到通过。
- 验收以 GitHub Releases 中 DMG 和 IPA 均可下载为准。发布说明应注明产物的签名状态。
