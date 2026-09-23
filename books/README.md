# 离线书籍

AOSA 系列（*The Architecture of Open Source Applications*）的离线副本，用于不开浏览器阅读。对应[学习地图](../backend-classic-models-learning-map.md)第 14 章的资料索引。

## 清单

| 文件 | 书 | 对应章节 | 来源 |
| --- | --- | --- | --- |
| `aosa-v1.pdf` | 卷一《Elegance, Evolution, and a Few Fearless Hacks》（2011） | nginx、Git、ZeroMQ、HDFS、Berkeley DB、Riak、NoSQL 生态 | [archive.org/details/aosa_v1](https://archive.org/details/aosa_v1) |
| `aosa-v2.pdf` | 卷二《Structure, Scale, and a Few More Fearless Hacks》（2012） | Scalable Web Architecture、SQLAlchemy、Twisted、MediaWiki | [archive.org/details/aosa_v2](https://archive.org/details/aosa_v2) |
| `posa.pdf` | POSA《The Performance of Open Source Applications》（2013） | Chrome 网络栈、Infinispan、Warp、Zotonic | [archive.org/details/perfosa](https://archive.org/details/perfosa) |
| `500lines/`（23 个 .html） | 500 Lines or Less（2016） | Raft 共识、DBDB 存储引擎、asyncio 爬虫、简单 Web 服务器 | [aosabook.org/en/500L/](https://aosabook.org/en/500L/) |

PDF 是印刷版式排版，页内文字可搜索、可复制。500 Lines 的页面由 monolith 固化成单文件 HTML，CSS、字体、图片全部内联，双击即可离线打开。

## 为什么是 Internet Archive

官网 `aosabook.org` 只提供 HTML 正文，[buy 页面](https://aosabook.org/en/buy.html)只有 Lulu / Kindle 付费链接，没有免费成书下载。四卷正文（不含代码）以 CC BY 3.0 授权，Internet Archive 上的条目是成书电子版，直链稳定。

500 Lines 没有对应的成书电子版（Lulu 卖付费 PDF），只有官网 HTML 和 [GitHub 源码](https://github.com/aosabook/500lines)，因此保存为单文件 HTML。

## 下载与更新

```bash
./fetch-aosa.sh          # PDF：已存在且大小正确的文件跳过；.tmp + 校验后改名，中断不留半成品
./fetch-500lines.sh      # 单文件 HTML：从官网首页目录表解析章节，逐页固化（需 brew install monolith）
```

脚本内置各文件期望字节数，书更新后无需改脚本（500 Lines 的章节列表从官网实时解析）。

## 阅读建议

- 卷一卷二按章节挑读，不必通读：先读你自己在用的系统（nginx、Git、ZeroMQ、HDFS）。
- POSA 一卷主题是性能，配合学习地图第 6 章的资源预算一起看。
- 500 Lines 每章是一个完整小程序，配套代码在 GitHub 仓库里，适合当"可运行的最小实现"参照。
