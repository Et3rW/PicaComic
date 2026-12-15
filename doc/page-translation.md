# 图片翻译

在阅读器里把页面上的对白翻译成目标语言。思路来自 [ccbkv/PicaComic](https://github.com/ccbkv/PicaComic) 的图片翻译功能：文字在本机识别，只把文字发给翻译服务，再把译文盖在原处。实现是本仓库自己写的。

## 怎么用

页面默认显示原图，打开漫画时不会自动翻译。点阅读器工具栏上的翻译按钮，整本都显示译文：从当前页开始，在后台把本章每一页依次翻译完，翻到后面的章节时也会继续翻译。按钮外圈显示本章的进度，完成后会提示。再点一下按钮就关闭翻译，换回原图，这本漫画的后台翻译都会停下。

翻译任务属于应用，不属于阅读器（`translation_tasks.dart`）：退出漫画后本章继续在后台翻译，翻完时提示是哪本哪一章。看过的上一章也会继续翻完。再打开一本还在翻译的漫画，会直接显示译文并接着原来的任务，不会从头再来。设置 → 图片翻译 → 翻译任务（阅读器里长按翻译按钮也有入口）列出进行中的和最近完成的任务，可以取消。应用被关掉或被系统杀掉后任务就没了；再打开那一章点翻译，已经翻好的页直接用，只翻剩下的。

后台每次同时处理两页。连续三页失败（比如 key 填错或额度用完）就会停下并提示原因，不会把整章都请求一遍。长按按钮可以看本章进度、重新翻译当前页、查看失败原因、进入设置。

## 一页是怎么翻译的

1. **找气泡和文本区**：气泡检测模型先标出页面上的对白气泡、气泡内文字区和气泡外文字区（`bubble_detector.dart`）。宽高比超过 2.2 的长条图会切成有重叠的几段分别检测，再在切口处拼接和去重。
2. **补找文字行**：文字检测模型（PP-OCRv6 tiny）再跑一遍，标出每一行字的位置，长条图同样分块检测并拼接（`text_detector.dart`）。
3. **归组与合并**：把文字行归到对应的文本区；同一气泡里挨着的文本区合并成一块；没有被文本区盖住的文字行按所在气泡或行距规则补成额外块（`text_blocks.dart`）。
4. **读字与过滤**：文字识别模型读出每一行，竖排的列先转成横的再读（`text_recognizer.dart`）。块内极低把握的单行不进原文但保留位置；按块来源分别过把握门槛（气泡内文字 0.5、气泡外文字 0.6、第二遍补漏 0.75），再筛掉纯标点和单字母，最后按漫画阅读顺序排序并采样气泡色与字色。
5. **翻译**：已经是目标语言的对话框跳过，其余的文字一次发给翻译服务（`translator.dart`）。
6. **重画**：在每个对话框上盖一块气泡颜色的底，把译文排进去，字号不超过原来的字（`page_renderer.dart`）。

第 1 到 4 步在单独的 isolate 里运行（`ocr_engine.dart`），不卡界面。整个流程由 `page_translation_service.dart` 调度。仅安装了旧检测模型（`det.onnx`）或气泡模型加载/运行出错时，自动退回“单遍文字检测 + 行距分组”的旧流程，不会导致整页无法翻译。

## 保存了什么

- **文字结果**（识别出的原文、译文、位置）存在 `page_translation.db`，不过期。同一页同一种目标语言只识别和翻译一次。
- **画好的图**放在图片缓存里，30 天后过期。被清掉后会用文字结果重新画，不用再请求翻译服务。
- **设置**在 `page_translation.json`。

设置 → App → 导出用户数据时，设置（含 API key）和文字结果都会一起导出（`translation_backup.dart`），导入时加回来：同一个翻译服务以导入的为准，同一页保留较新的译文，本机原有的不会被删掉。画好的图不导出，用到时会从文字结果重新画，不再请求翻译服务。WebDAV 同步只带设置，不带 API key 和文字结果；同步下来的服务没有 key 时，保留本机已有的 key。

## 模型

不随安装包分发，在设置里下载，新装共约 30 MB，放在应用数据目录的 `translation_models/`。

| 文件 | 大小 | 模型 | 来源 |
| --- | --- | --- | --- |
| `bubble.onnx` | 11.1 MB | comic-text-and-bubble-detector (`detector-v4-s_int8.onnx`) | HuggingFace `ogkalu/comic-text-and-bubble-detector`（及其镜像），固定修订并校验大小与 SHA-256 |
| `det6.onnx` | 1.8 MB | PP-OCRv6 tiny 文字检测 (`inference.onnx`) | HuggingFace `PaddlePaddle/PP-OCRv6_tiny_det_onnx`（及其镜像），固定修订并校验大小与 SHA-256 |
| `rec.onnx`、`dict.txt` | 16.7 MB | PP-OCRv5 mobile 文字识别，支持简繁中文、日文、英文，横排和竖排 | RapidOCR 发布的 ONNX 版本，ModelScope `RapidAI/RapidOCR` |

老版本已经下载过旧检测模型 `det.onnx`（PP-OCRv4 mobile）的用户仍可照常翻译；设置页会提示可更新气泡检测模型（仅补下 `bubble.onnx` 和 `det6.onnx`，约 12.9 MB），全部校验通过后自动清理不再使用的 `det.onnx`。

上述四个模型均采用 Apache-2.0 许可，完整来源、修订与许可声明见 [third-party-notices.md](third-party-notices.md)。

运行模型用 ONNX Runtime。`ort.dart` 通过 FFI 直接调用它的 C 接口，没有用 Flutter 插件。运行库只在 Android 的构建里引入（`android/app/build.gradle` 里的 `onnxruntime-android`），所以**目前只有 Android 能用**，iOS 和 macOS 的安装包不受影响，设置页会显示“暂不支持”。

## 翻译服务

| 接口格式 | 说明 |
| --- | --- |
| OpenAI 兼容 | `POST {地址}/chat/completions`。OpenAI、DeepSeek、通义千问、智谱、Kimi、豆包、硅基流动、OpenRouter、本机的 Ollama 等都是这个格式 |
| Claude | Anthropic 的 Messages 接口 |
| Gemini | Google 的 Gemini 接口 |
| Google 翻译 | 免 key 的公开接口，普通机器翻译，不使用提示词 |

- 设置里的“服务商预设”只是帮忙填好地址和一个模型名。模型名会过时，编辑页里可以点“获取模型列表”从服务商那里取当前的列表。
- 请求里带着 key，所以不走应用的网络日志。
- 各种格式的“拒绝翻译”都会被识别出来，不会当成译文显示；这一页会显示原图，长按翻译按钮能看到原因。
- 模型返回的条数和发出去的不一致时，整页算失败，不会错位显示。

## 测试

- `test/page_translation_*_test.dart`：检测、气泡输出换算与长图切段拼接、归块合并与把握门槛、模型下载与升级、各接口格式的请求和回答、整页流程（识别结果由测试提供，翻译服务是替身，解码和绘制是真的）。随 `flutter test` 运行。
- `test/page_translation_ocr_test.dart`：用真实模型跑新旧两条流程读样例页面，以及可选的多页对照测试。需要桌面版的 ONNX Runtime 和模型文件，默认跳过：

  ```bash
  PICA_ORT_LIB=/path/to/libonnxruntime.dylib PICA_OCR_MODELS=/path/to/models flutter test test/page_translation_ocr_test.dart
  ```

  `models` 目录里放 `bubble.onnx`、`det6.onnx`、`rec_zh.onnx`（即上表的 `rec.onnx`）、`dict_zh.txt`（以及用于测旧流程的 `det.onnx`）。额外提供 `PICA_OCR_PAGES=/path/to/pages_and_jsons` 时，会对目录内每张图跑一遍新流程并打印与参考 JSON 的块数差异。

## 已知限制

- 只有 Android，而且只有 arm64-v8a 设备。x86_64 的运行库（约 23 MB）没有打进安装包，模拟器和 x86 设备上会显示“暂不支持”。
- 原来的字目前仍是用一块底色盖住的，尚未按画面擦字或按气泡形状重排。气泡是纯色时看不出来，压在画面上的字会留下一块色块。
- 识别模型仍是通用文档 OCR，手写体、艺术字、拟声词以及日文竖排里的长音符和小假名容易读错或漏掉；把握不足的框会被丢掉。
- 没有跨页的译名表，同一个人名在不同页可能译法不同。
- 画好的页面是 PNG，比原图大，会多占一些图片缓存。
