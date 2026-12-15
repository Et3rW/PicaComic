# 第三方模型与许可声明

本应用图片翻译功能在运行时由用户在设置页按需下载以下第三方模型文件，不随安装包分发。**以下四个模型文件均按原样下载使用，未对模型权重、结构或词典内容做任何修改。**

## 模型清单

| 本地文件名 | 原始文件 | 来源仓库 | 修订 / 分支 | 大小 / SHA-256 | 许可 |
| --- | --- | --- | --- | --- | --- |
| `bubble.onnx` | `detector-v4-s_int8.onnx` | https://huggingface.co/ogkalu/comic-text-and-bubble-detector | `16e8a622f91fabc6b5b65c96d32d1183f8843546` | 11,120,765 字节<br>`5fe9e4f576e49d4e7e8b0e029d6d3cdc252abd4694113e1cae120e62c931ea79` | Apache-2.0 |
| `det6.onnx` | `inference.onnx` | https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_det_onnx | `2ba1506c0380b8f0b03dd142459aac66d4421f6c` | 1,780,590 字节<br>`193bab7a04fca699a6c82e6abb5b81bdb28177f0abd4062552b04908dafb19f8` | Apache-2.0 |
| `rec.onnx` | `onnx/PP-OCRv5/rec/ch_PP-OCRv5_rec_mobile.onnx` | https://www.modelscope.cn/models/RapidAI/RapidOCR（转换自 PaddleOCR PP-OCRv5 mobile 识别模型） | `master` | 约 16.6 MB | Apache-2.0 |
| `dict.txt` | `paddle/PP-OCRv5/rec/ch_PP-OCRv5_rec_mobile/ppocrv5_dict.txt` | https://www.modelscope.cn/models/RapidAI/RapidOCR（来自 PaddleOCR PP-OCRv5 词典） | `master` | 约 74 KB | Apache-2.0 |

## 许可说明

上述四个文件均采用 **Apache License, Version 2.0** 许可发布。完整许可条款见：

https://www.apache.org/licenses/LICENSE-2.0

除适用法律要求或书面同意外，按 Apache-2.0 许可分发的软件和模型均按“现状”提供，不附带任何明示或暗示的担保或条件。
