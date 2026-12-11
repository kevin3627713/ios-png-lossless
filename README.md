# PNG 无损压缩（iOS）

在 iPhone 本机压缩「照片」中的原始 PNG。不会缩小分辨率、降低位深、量化颜色或把 PNG 转成 JPG。项目使用 Flutter 和原生 iOS PhotoKit，沿用无本地 Mac 的 GitHub Actions 构建方式，保留模板的 MIT 许可。

## 手机上怎么用

1. 授权访问「照片」。App 在前台识别已授权的 PNG；有限访问时只能扫描你授权的照片。需要下载的 iCloud 原图由系统照片服务读取，压缩本身不上传图片。
2. 勾选图片，选择 **快速 / 均衡 / 最大**。「最大」默认尝试更多筛选和 zlib 编码选项，并在较小、内存可承受的图片上比较 Zopfli 结果，可能更慢。不承诺每张都能变小，也不保证达到理论最小值。
3. 查看压缩结果，再选 **保存到文件**、**另存到照片** 或 **保留压缩版，删除原图**。请先用「另存」试几张，确认结果符合预期。

### 替换的含义

iOS 不支持原地覆盖照片库中的原始资源。替换是先导入一张新照片，核对读回的 PNG，再让你审核清单并确认删除。没有更小的结果、无法验证、已知编辑/共享限制或权限不足的原图不会被删除。拒绝或取消删除后，已经保存的副本可能仍在照片库里。

只改 PNG 像素数据的压缩表示；不改像素内容或其他保留的数据块。不能可信保留的数据结构直接跳过。新照片尽可能复制可写项目，比如拍摄时间、位置、收藏和可编辑的普通相簿归属。保留不了的会在结果中说明。照片对象 ID、编辑历史、系统生成的排序与分组、共享关联等并不属于 PNG 文件，不能保证随新照片继承。

请勿替换 iCloud 共享照片图库中的照片；系统公开 API 并不总能识别共享库归属。开启 iCloud 照片时，删除可能同步到其他设备。「最近删除」由系统管理，本 App 不会清空它，压缩差额也不等于立即腾出的本机容量。

## GitHub Actions / IPA

工作流在 Ubuntu 上分析 Flutter 源码、运行 Flutter 与原生 PNG 测试，再在 Apple Silicon macOS runner 上用固定 Flutter 与 Xcode 版本编译 iPhone arm64 包。打开 **Actions → iOS IPA → 对应运行 → ios_unsigned_ipa** 下载产物和 SHA-256。解开 Artifact ZIP 后得到 `.ipa`，它的内部结构为 `Payload/Runner.app`。

签名和相册真机验证是两件额外的事：**未签名 IPA 不能直接安装到普通 iPhone**。通过 Apple 的开发/Ad Hoc 签名或 TestFlight 安装时，请使用合适的 Bundle ID、证书和描述文件。不要把证书、描述文件或含个人资料的签名产物上传到公开仓库。

本地（有 Flutter）可运行：

```sh
flutter pub get --enforce-lockfile
flutter analyze --no-pub --fatal-infos
flutter test --no-pub
bash tools/png-tests/run.sh
```

许可见 [LICENSE](LICENSE)。

Zopfli 的版本与许可见 [第三方说明](ios/Runner/vendor/zopfli/UPSTREAM.md)和 [Apache-2.0 许可证](ios/Runner/vendor/zopfli/LICENSE)。
