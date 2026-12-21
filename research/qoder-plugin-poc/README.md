# Qoder 社区插件：独立离线验证

> 归档说明（2026-12-21）：原目录 `baocode-qoder-plugin-poc` 中只保留了本文件和 `poc/` 脚本。`artifacts/`（Node 和两版插件包，可从下文的地址重新下载）和 `results/`（运行报告）已删除。脚本里的路径按原来的目录结构编写，复跑前要先重建 `artifacts/`。

基线：BaoCode `2cbb75dc`，WSL Linux x64，Node 24.16.0。独立于产品和 Magpie 应用；不是可连接账号的网关。

运行环境：当前工作区与 `baocode` 放在同一个父目录，使用 WSL 内的 Dart SDK。在 WSL root 下从本目录运行（需要权限创建临时网络命名空间并切换根目录，不要以 root 直接运行插件）：

```sh
python3 -I poc/check.py /root/.cache/baocode-flutter-3.47.5/flutter/bin/cache/dart-sdk/bin/dart
```

运行器仅使用现成归档。每次在 `results/` 新建一份报告，不修改项目。Node 及两版 npm 包分别存放于 `artifacts/`，原始来源：

- https://nodejs.org/dist/v24.16.0/node-v24.16.0-linux-x64.tar.xz
- https://registry.npmjs.org/@magpie-community/opencode-qoder-auth/-/opencode-qoder-auth-0.2.108.tgz
- https://registry.npmjs.org/@magpie-community/opencode-qoder-auth/-/opencode-qoder-auth-0.2.109.tgz

`check.py` 在解包前验证固定摘要，只放行指定文件；用独立网络命名空间、临时 chroot、空环境、非特权 UID 和 Node 文件权限限制运行插件。校验值用于固定样本，不能证明发布者可信。不要把此测试环境当作生产沙箱。

`host.mjs` 通过包的 `main` 加载两个 OpenCode 1.x 插件工厂（不是默认 `exports` 的 OpenCode 2.x 接口），用模拟账号和内存 fetch 替代 Qoder 网络服务。合成样本参考社区插件的 [stream.test.mjs](https://github.com/magpie-community/plugins/blob/1f05fd818f63e9deb66db063cc90f8c07d6c8187/packages/qoder/stream.test.mjs) 和 [native-tools.test.mjs](https://github.com/magpie-community/plugins/blob/1f05fd818f63e9deb66db063cc90f8c07d6c8187/packages/qoder/native-tools.test.mjs)。

`bridge.dart` 引用项目现有请求和响应转换器，通过标准输入输出交互。第一轮解析分片工具参数，第二轮回传固定模拟结果。宿主等待 Dart 确认第一段可见文本后才发送尾段，验证增量输出。还检查工具 ID、结束原因以及输入、缓存和输出 token 计数。

先验证 0.2.108，再验证 0.2.109；将旧包配上新版校验值，确认拒绝后当前版本不变，再切回旧版重新跑。使用临时版本指针，每版启动独立进程。不验证运行中热切换、在线下载安装、真实登录与续期、实际模型权限、Credits 计费或 Windows 原生运行环境。不得把真实凭据传入本离线程序。
