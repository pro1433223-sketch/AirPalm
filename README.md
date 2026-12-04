# AirPalm · AirPods 合盖体感鼠标

把两只已配对的 AirPods 留在充电盒里，合盖后转腕移动 Mac 光标。轻敲盒子正面一下即可左键单击，扭腕切换滚动。**AirPods 5 支持仍属实验功能。**

> AirPalm is an experimental macOS air mouse for paired AirPods inside their closed case. The earbuds supply motion data; the charging case is not a Bluetooth mouse or audio output.

## 下载与构建

- 在发布页的 Assets 下载 macOS arm64 ZIP，解压后将 AirPalm.app 拖入「应用程序」。这是适用于 Apple 芯片 Mac 的实验版，使用临时签名，未经过 Apple 公证。[下载 AirPalm 1.2.4](https://github.com/pro1433223-sketch/AirPalm/releases/tag/v1.2.4)
- [下载源码 ZIP](https://github.com/pro1433223-sketch/AirPalm/archive/refs/heads/main.zip)。在有 Xcode / macOS SDK 的 Mac 上运行 `zsh ./build.sh` 可从源码构建，默认输出到项目上一级的 `outputs/AirPalm.app`，也可用 `AIRPALM_OUTPUT` 指定路径。
- 应用最低系统版本声明为 macOS 14；AirPods 5 真机记录来自 macOS 15.8.3 的 Mac mini。最低声明不等于所有组合均已实测。

## 第一次怎么用

1. 在 Mac 的蓝牙设置中配对 AirPods，把两只耳机放进盒内，打开 AirPalm。按需给它蓝牙和辅助功能权限。
2. 选择设备并点「连接」。先开盖，等应用提示再合盖。校准时按引导把盒子放稳，再按习惯的握姿对准屏幕。
3. 在训练页轻敲盒子正面的同一位置三次，每敲一下亮一个点。完成后会保存敲击方向。可以跳过训练，也可以从「设置 → 左键单击 → 训练单敲」重练。
4. 转腕移动，轻敲盒正面一下即可左键单击，绕指向轴扭转后滚动。默认按 `fn + Control` 暂停。用「文件 → 断开连接」结束会话，或按 `⌘Q` 退出应用。

## 做了什么，验证到哪

| 项目 | 实现和验证 |
| --- | --- |
| AirPods 5 合盖移动 | 选定已配对耳机，确认开盖时有新鲜的传感器样本，再切入合盖会话。无线充电盒版在本机完成过合盖校准，并持续收到运动数据超过 60 秒。 |
| 方向与光标 | 加速度与陀螺仪计算姿态。校准保存握姿和屏幕边缘映射，平滑更新指针；传感器断流时暂停，避免指针继续漂移。 |
| 点击与滚动 | 单敲结合方向、力度和敲击前的运动判断，默认力度为 0.005 g，可在 0.005–0.300 g 调整。1.2.4 通过轻敲与防误触回放，AirPods 5 无线充电盒版已在一台 Mac mini 上成功试用单敲。滚动用扭转手势切换。 |
| 使用和恢复 | Mac 麦克风正在使用时阻止开始；连接过程可能短暂重连耳机并改变音频路由，退出会尝试恢复。合盖会话寿命随型号和固件而变，不保证长期保持。 |
| 其他 AirPods 5 | USB-C 充电盒版已列入实验识别范围，尚无同等级真机验证。 |

这是 **耳机 → Mac** 的运动数据路径。软件不刷写固件，也不是让充电盒播歌的项目。技术结构、测试口径和风险见 [实现说明](Docs/IMPLEMENTATION.md)。

## 来源和许可

AirPalm 衍生自 [AirPointer](https://github.com/oscarcreatess/airpointer)，本地移植基于 [anmolbrian 分支的固定提交](https://github.com/anmolbrian/airpointer/tree/25c6fc93a08b42135971f0913a38aa44a649c7e9)，AirPods 5 的备用运动数据支持参考 [上游实验补丁](https://github.com/musubipapi/airpointer/pull/2)。保留上游 [MIT 许可](LICENSE) 与 [素材归属](Assets/LICENSE.md)。公开包不包含 Apple AR 模型、其衍生渲染或个人设备日志。
