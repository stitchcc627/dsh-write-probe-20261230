# 口袋鱼实验室 PocketFish Lab — 云端构建仓库

个人自用的 Fish Pocket 改造版构建仓库。基于 [Fish Pocket](https://github.com/imsai-sh/fish-pocket)（上游）与个人 fork `stitchcc626/fish-pocket` 的 `feature/ish-phone-runner` 分支，叠加本仓库 `overlay/` 的改动，在 GitHub Actions 云端 macOS 上构建未签名 IPA，供本人用全能签（免费 Apple ID 开发签名）安装。非官方版，非商用。

改动：iSH-ARM64 + Alpine 双轨 Linux shell、终端环境切换、自研手机操控 Runner（WebDriverAgent 路线，移除 iCTRL 依赖）、操控状态中心与向导。许可证见 overlay 内 README 与 THIRD_PARTY_NOTICES.md（Fish Pocket MIT+附加条款、iSH GPLv3、WDA BSD、Alpine 各包各自许可证）。
