# Legado 书源 JS API 支持清单

本客户端（什锦铺）的 Legado 书源引擎以纯 Dart 的 `js_interpreter` 为宿主，
按 [Legado](https://github.com/gedoor/legado) / [Legado_Max](https://github.com/Suml-1/Legado_Max)
的语义实现 `java.*`、内置变量、源对象方法与登录 UI。

实现位置：

| 文件 | 作用 |
| --- | --- |
| `lib/services/legado_js_bootstrap.dart` | 注入到每个 JS 上下文的宿主 API 预置脚本（`java` / `cookie` / `cache` / `source` / `book` / `chapter` / `result`） |
| `lib/services/legado_js_engine.dart` | JS 执行、变量水合、宿主通道（HTTP / 文件 / 加密 / WebView）、异步提升 |
| `lib/services/legado_source_store.dart` | 按书源隔离的 Cookie、登录头、登录信息、变量、deviceId |
| `lib/models/legado_login_ui.dart` | `loginUi` v1 / v2 模型与动作结果解析 |
| `lib/services/legado_login_service.dart` | 登录流程（保存表单 → `login()` / `loginAction()` → `loginCheckJs`） |
| `lib/pages/legado_source_login_page.dart` | 登录界面 |

## 内置变量

`java`、`baseUrl`、`key`、`page`、`title`、`src`、`book`、`chapter`、`source`、
`result`、`cookie`、`cache`、`rssArticle`、`fromBookInfo`、`nextChapterUrl`、
`isLongClick`、`infoMap`、`speakText`、`speakSpeed`。

`result` 与 Legado 一样按 JSON 解析：字符串 `result` 保持字符串，对象/数组可直接
`result.title`、`result[0].name`。

## `java.*`

- **网络**：`ajax`、`ajaxAll`、`ajaxTestAll`、`connect`、`get`、`post`、`head`
  （`java.get(key)` 为变量读取，`java.get(url, header)` 返回响应体字符串；
  `connect`/`post`/`head` 返回带 `body()`/`code()`/`headers()`/`statusCode()`/`cookie()` 的响应对象）
  `ajaxTestAll(urls, timeout)` 是**并行**测速：网络错误不抛异常，错误类型
  由 `callTime()` 以负数码值给回脚本（-1 超过设定时间、-2 超时、-3 域名错误、
  -4 连接被拒绝、-5 连接被重置、-6 SSL 证书错误、-7 其它错误），
  `timeout` 单位为毫秒，成功时 `callTime()` 是响应耗时；失败结果 `code()` 为 0、
  `body()` 为空串。
- **WebView**：`webView`、`webViewGetSource`、`webViewGetOverrideUrl`、`startBrowser`、`startBrowserAwait`、`getVerificationCode`
- **编解码**：`base64Encode`/`base64Decode`/`base64DecodeToByteArray`、`hexEncodeToString`、`hexDecodeToString`、`hexDecodeToByteArray`、`encodeURI`、`htmlFormat`
- **摘要与签名**：`md5Encode`、`md5Encode16`、`digestHex`、`digestBase64Str`、`HMacHex`、`HMacBase64`
- **非对称加密与签名**：`createAsymmetricCrypto`（`setPrivateKey`/`setPublicKey`/
  `encrypt`/`encryptHex`/`encryptBase64`/`decrypt`/`decryptStr`）、`createSign`
  （`setPrivateKey`/`setPublicKey`/`sign`/`signHex`/`signBase64`/`verify`）
- **对称加密**：`createSymmetricCrypto`（`encrypt`/`encryptHex`/`encryptBase64`/`decrypt`/`decryptStr`/`decryptHexStr`），以及 `aes*` / `des*` / `tripleDES*` 便捷函数（含 `*ArgsBase64Str` 变体）
- **文件**：`getFile`、`readFile`、`readTxtFile`、`writeTxtFile`、`deleteFile`、`importScript`、`cacheFile`、`downloadFile`（沙箱目录 `cacheDir/legado_files`）
- **其它**：`timeFormat`、`timeFormatUTC`、`strToBytes`、`bytesToStr`、`t2s`、`s2t`、`toNumChapter`、`toURL`、`randomUUID`、`androidId`、`getWebViewUA`、`toast`、`longToast`、`log`、`logType`、`copyText`、`openUrl`、`getCookie`、`getReadBookConfig*`、`getTheme*`、`getString`、`getStringList`、`getElement`、`getElements`、`put`、`get`、`setContent`、`reGetBook`、`refreshTocUrl`、`upLoginData`、`reLoginView`

`java.getFile(...)` 返回对象支持 `exists()`、`length()`、`readText()`、`readHex()`、`writeText()`、`delete()`。

## 源对象

`source`：`getKey`、`getTag`、`getName`、`getLoginJs`、`login`、`getHeaderMap`、
`getLoginHeader`、`getLoginHeaderMap`、`putLoginHeader`、`removeLoginHeader`、
`getLoginInfo`、`getLoginInfoMap`、`putLoginInfo`、`removeLoginInfo`、`getVariable`、
`setVariable`、`put`、`get`、`evalJS`、`refreshExplore`、`refreshJSLib`、
`putConcurrent`。

`book` / `chapter`：读写常用字段（`book.name`、`book.author`、`book.bookUrl`、
`chapter.title`、`chapter.url`、`chapter.index` 等）与 `putVariable` / `getVariable`。

`cookie`：`getCookie`、`setCookie`、`replaceCookie`、`removeCookie`、`getCookieHeader`。
`cache`：`get`、`put`、`delete`。

## 登录

- **v1**：`loginUi` 为 JSON 数组（或 `@js:` / `<js>` 脚本返回数组），行类型
  `text` / `password` / `toggle` / `select` / `label` / `button`；点「登录」保存
  `loginInfo` 后执行 `loginUrl` 中的 `login()`，按钮 `action` 为绝对 URL 时外部打开，
  否则执行脚本。
- **v2**（Legado_Max）：`loginUi` 为 `{"version":2}`，行由 `loginUi(state)` 返回，
  按钮走 `loginAction(action, state, form)`，支持 `state` / `error` / `login` / `close`
  指令。
- `loginCheckJs` 用于检测登录态。

## 脚本语义兼容（真实书源适配）

Legado 的 JS 运行在 Rhino 上，脚本是「同步阻塞」语义；本客户端用纯 Dart
`js_interpreter`，因此执行前会做一次源码改写（`lib/services/legado_js_asyncify.dart`），
并补齐几处 Rhino 特有的求值语义。

- **同步 IO 异步化**：`java.ajax` / `ajaxAll` / `ajaxTestAll` / `connect` / `get` /
  `post` / `head` / `webView*` / `startBrowserAwait` / `getVerificationCode` /
  `cacheFile` / `downloadFile` 会被补上 `await`，因此 `JSON.parse(java.ajax(url))`
  这类写法可以直接跑。
- **`jsLib` 依赖分析**：只有真正需要等待网络的函数（自身含宿主调用，或调用了这种
  函数）才改成 `async`，纯工具函数保持同步——否则出现在模板字符串插值里的调用会
  变成 `await`，而模板插值不支持 `await`，整段脚本会语法报错。
- **`this` 与全局宿主对象**：脚本统一包进 `(async function(){...}).call(globalThis)`，
  `this.java` / `this.source` 与顶层 `java` / `source` 等价；`globalThis` 上同时挂载
  `java` / `cookie` / `cache` / `source` / `book` / `chapter` / `result`。
- **声明降级与撞名**：`let` / `const` 降级为 `var`（规避 TDZ），脚本内与宿主对象
  同名的声明（如 `let cache = ...`）会整体改名加 `$` 后缀。
- **「最后一个表达式即返回值」**：以 `if/else` 块收尾、或「声明 + 末尾表达式」
  （ASI、不写分号）的脚本会被自动补上 `return`
  （`lib/services/legado_js_last_value.dart`），例如正文规则
  ```js
  if (type == 'novel') { data.content } else if (type == 'comic') { ... }
  ```
- **`data:` 内联数据**：`data:;base64,<payload>,{"type":"novel"}` 形式的章节 URL
  直接本地解码，逗号后的 JSON 不会被误当成请求选项。
- **`java.getString(rule)` 上下文**：优先对当前解析内容（`result`）求值，其次才用
  整篇响应文本。
- **无前缀 JSON 路径**：响应是 JSON 且规则不以 `@css:` / `class.` / `tag.` / `id.`
  开头时，`data.data[*]` 这类规则按 `$.` 前缀解析；取到数组时按行拼接（Legado 语义）。
- **`Date.prototype.toLocaleString`**：输出 `YYYY/MM/DD HH:mm:ss`（书源用它拼更新时间）。
- **`book.type` 等字段可写**：`type` / `group` / `wordCount` / `latestChapterTime` /
  `lastCheckTime` / `canUpdate` 都有 setter。
- **发现页频道**：`exploreUrl` 返回 JSON 字符串数组或纯 URL 列表时同样能拆成频道。
- **分卷**：`ruleToc.isVolume` 命中的条目作为卷标题保留（`isVolume = true`，无正文地址）。

### 登录界面（loginUi）

- **宽松 JSON**：书源手写的 `loginUi` 常有单引号键、裸键、尾逗号（Gson lenient），
  现在走 `LegadoLenientJson` 宽容解析；解析失败才提示「解析失败」。
- **无 action 的按钮**：`type: 'button'` 但没有 `action` 时按「分区标题」渲染，
  不可点击但不会让整张表单判为非法；未知 `type` 降级为纯文本。
- **`loginUrl` 动作脚本**：`queryToken()` / `getTempToken()` / `_login()` 等按钮
  动作会连同 `loginUrl` 里的函数定义一起执行；脚本内调用 `jsLib` 异步函数的函数
  会自动变成 `async`（否则会报 `Expected ')' after expression`），`login()` 本身
  也以 `await` 调用，保证登录态写完再返回。
- **`source.put` 持久化**：`source.put('account_id', ...)` / `hostIndex` / `type` /
  `androidId` 等书源变量现在落盘（`fq_legado_source_values_v1_*`），跨规则、跨次
  执行都读得到——之前只存在单次执行的内存里，登录后立刻丢失。

### 登录界面排版（flex，对齐 Legado）

`loginUi` 的每一行可以带 `style`（即 Legado 的 `FlexChildStyle`），排版按 Legado 的
`SourceLoginDialog` 语义走——**所有行共用一个 flex 容器，而不是一个控件一行**：

| 字段 | 效果 |
| --- | --- |
| `layout_flexBasisPercent` | 宽度权重（如 `0.32` 即一屏 1/3，一行放三个）；为 0/缺省时按权重均分 |
| `layout_flexGrow` | 行内剩余空间按此比例分配（auto 宽度） |
| `layout_wrapBefore` | 强制在控件前换行 |
| `layout_justifySelf` | 控件内部对齐：`left` / `center` / `right` |
| `layout_flexShrink` / `layout_alignSelf` | 解析保留，垂直对齐按行高居中处理 |

- 折行由 `LegadoLoginLayout.lines()` 计算：权重累计超过 1 或遇 `wrapBefore` 就换行，
  容差 `1e-4`（避免 `0.32 × 3 > 1` 的浮点误判）。实例：「黄果短剧」源 20 个控件折成
  9 行（4 个整行 + 5 行 × 3 个线路按钮）。
- `viewName` 是显示文案，可以是 JS 表达式（`"FQ_siteName(0)"`），在 `loginUrl` 作用域
  里求值，形如 `'固定文案'` 时直接去引号；求值失败或为空时退回 `name`。每次登录动作
  执行完（含 `java.reLoginView` 重绘）都会重新求值刷新按钮文案。
- 窄格子里的按钮单行显示并省略（`maxLines: 1` + `ellipsis`），`toggle` 用紧凑开关，
  `select` 用 `isExpanded: true` 防溢出。

### 图书类型：`book.type` 与 `bookSourceType`

- `BookType` 是**按位**标志：`4` 视频、`8` 文本、`32` 音频、`64` 图片（漫画）、
  `128` 只提供下载、`256` 本地……因此 `8|64 = 72` 这种组合值按漫画处理。
- 书源条目变成书时，先按书源类型给默认值（同 Legado 的
  `BookSource.getBookType()`）：`bookSourceType` `0` 文本→`8`、`1` 音频→`32`、
  `2` 图片→`64`、`3` 下载→`8|128`、`4` 视频→`4`；
  随后规则脚本里的 `book.type = ...` 覆盖它（脚本写 `0` 视为「没写」，保留默认）。
- 所以**纯视频源（`bookSourceType = 4`）即使目录脚本不写 `book.type`，也会按
  视频打开**，走 `LegadoMediaPage`；纯音频源、漫画源同理。

### 封面、漫画、听书与视频

- **封面**：规则脚本常用 `cover\n@js:\ngetFileUrl(result, this)`，返回的是
  `地址,{"headers":{"Referer":"example.test"}}`。模型上拆成
  `LegadoBookItem.coverImageUrl` 与 `coverImageHeaders`，界面统一用
  `LegadoCover`（发现列表、搜索候选、详情页、听书播放页）。
  **这类站点不带 `Referer` 取图一律 403**，裸用 `coverUrl` 会显示成空图。
- **漫画**：`ruleContent.imageStyle` 非空或 `book.type=64` 时，正文里的
  `<img>` 被拆成带请求头的图片列表交给漫画阅读器；阅读器按**在线**取图
  （此前误传 `offlineOnly: true`，导致未下载的章节一律提示「离线缓存不可用」）。
- **听书 / 视频**：走 `LegadoMediaPage`，一律交给原生播放器解码。
  - 正文脚本给出直链（mp3/m4a/mp4/m3u8）。
  - 需要请求头的直链由 `LegadoMediaProxy` 起一个只监听 `127.0.0.1` 的
    本地代理转发（原生播放器无法带 `Referer`），Range 原样透传，
    m3u8 里的分段地址也会被改写成代理地址（分段请求同样要带请求头）。
  - **不要按扩展名判断分段类型**：这类 m3u8 的分段叫 `000.jpg`、内容声明
    也写 `image/jpeg`，但首字节是 `0x47`，实际是 MPEG-TS。按图集轮播会黑屏，
    必须当普通 HLS 交给播放器。
  - **Android 必须依赖 Media3 的清单模块**：HLS / DASH / SmoothStreaming 在
    Media3 里都是可选 artifact（`media3-exoplayer-hls` 等）。不引的时候
    ExoPlayer 在 `setMediaItem` 阶段就同步抛异常，插件只报
    `NativePlaybackException: Player creation failed`，看起来像「播放器建不起来」
    其实是「没有 HLS 解析器」。短剧一直是 mp4，所以这个坑直到书源播 m3u8
    才暴露；R8 还要给这三个包名留 keep（反射按类名找 Factory）。
  - 正文里的地址常被中文标点粘住（`…/a.m3u8。`），`LegadoMediaRef` 会裁掉
    尾部的标点/引号/不可见字符，带签名与百分号编码的地址原样保留。
  - 创建失败时播放页会把原生异常链（类型 + 消息 + 栈顶）显示在错误文案下方，
    不再只有一句 `Player creation failed`。
- **书架条目的 `kind`** 按图书类型给（`manga` / `audio` / `video` / `book`），
  漫画必须是 `manga`，否则离线下载会报「漫画下载需要有效的漫画条目」。
- **漫画下载取图不能走后端**：`ComicDownloads` 默认的图片加载是
  `api.comicImages(chapter.itemId, bookId: item.id)`，那是自家后端的条目 id；
  书源书的 `item.id` 是 `legado:...`、章节 id 是 url 的 sha256，后端一律回
  `full chapter content missing`。现在 `LegadoComicImages` 接管：按 item.id
  取回记住的书源与书 → 目录里按章节 id 找回原章节 → 跑 `ruleContent` 拿图
  （图片自带的 `Referer` 请求头会传给下载器）。阅读器里从书架进入、没有
  `chapterLoader` 的书源漫画也走同一入口。
- 已知限制：`java.openVideoPlayer` 仍未实现，视频分支里依赖它的书源只会
  走我们的内置播放页；桌面端依赖原生播放器插件，未实现时会提示加载失败。

### 发现 / 搜索翻页

- `explore(source, channelUrl, page: n)` 与 `search(source, keyword, page: n)` 一直
  支持 `page`；书源里的 `{{page}}` / `searchPage` 会被替换，`@js:` 规则里可直接读
  `page` 全局变量。
- 界面上这两处都改成滚动到底自动加载下一页：列表末尾有「上拉加载更多 / 没有更多了」
  提示，翻到空页或整页都是重复条目就停止。
- 第一页不满一屏（`maxScrollExtent == 0`）时自动补页，避免内容少的频道永远翻不动。
- 聚合搜索目前仍是一次请求（各来源各自返回一页），单书源搜索才按页追加。

### `book.type`（图书类型）

书源脚本可以按书籍类型动态改图书类型，本客户端支持四个值：

| `book.type` | 类型 | 打开方式 |
| --- | --- | --- |
| `8` | 小说 | 文本阅读器（`ReaderPage`） |
| `64` | 漫画 | 漫画阅读器（正文 `<img>` 拆成图片） |
| `32` | 听书 | 原生播放页（音频直链） |
| `4` | 视频 | 原生播放页（m3u8 / mp4 直链） |

- `book.type` 可以在详情脚本或目录脚本里写（`book.type = 64`），客户端会把值读回
  `LegadoBookItem.type`，随书架 / 阅读历史一起持久化；`0` 或未知值按小说处理。
- 目录接口返回的章节会同时带回改过的 `book`，`tocWithBook()` 是带上类型的版本，
  `toc()` 仍只返回章节列表。
- 漫画正文的 `<img src="https://host/a.jpg,{...headers}">` 会拆出图片地址与请求头
  （书源用 `getFileUrl` 拼的 Referer / UA 不会丢），`LegadoChapterContent.images`
  就是这组图；文字部分照旧进 `paragraphs`。
- 听书 / 视频的正文规则通常只返回一个媒体直链，客户端会从正文里取第一个
  `m3u8/mp4/mp3/m4a/aac/flac/wav/ogg` 地址交给播放页。

### 脚本错误与接口错误

- 书源脚本抛出的错误一律包成 `LegadoJsRuleException`，`toString()` 会带上
  接口自己报的错、出错规则的首行，以及「Token 可能已过期」这类提示。之前
  Promise 被 reject 时 Dart 只拿到一个裸 `JSObject`，页面就显示
  `[object Object]`（这类书源 Token 过期时最典型）。
- 请求接口返回 `{"code":403,"error":"no token provided"}` 这类统一错误响应时，
  `bookInfo` / `toc` 会在跑规则前直接抛出可读错误，而不是解析出一本空书。
- `java.ajax` / `java.ajaxAll` 失败时不再把 Dart 异常抛回脚本（Legado 里它们
  只返回空字符串 / 空响应），书源自己的 `try/catch` 才能正常兜底。
- `java.toast(msg, isLong)` 的双参调用取值修正，提示文案不再带 `, true]` 尾巴。

### `java.ajaxAll` 的返回值

对齐 okhttp 的 `StrResponse`：`res[i].body()` / `raw()` / `callTime()` 都有，且
`body` / `code` / `url` / `message` / `callTime` 同时支持函数调用与属性访问（`res.body`
与 `res.body()` 等价），`res.code >= 200` 这类比较也能用。

- `raw()` 返回 `code` / `message` / `url` / `body` / `isSuccessful` / `toString()`；
  `toString()` 形如 `Response{protocol=http/1.1, code=200, message=, url=...}`，与书源里
  `str.match(/url=(\S+?)\}/)` 之类的解析脚本兼容。

### `data:` 内联地址

- **响应体是 hex 编码**（与 Legado 一致）：`data:;base64,<b64>,{...}` 解码后按 hex
  返回 `body`，`bodyBytes` 是原始字节。这类书源把书号 / 章节号塞进这种地址当
  `tocUrl`、`chapterUrl`，规则脚本再用 `java.hexDecodeToString(result)` 解回 id；
  返回原文会让该函数拿到非 hex 字符而抛错，线上表现为目录解析失败（`[object Object]`）。
- 结尾的 `,{...}` 是书源自带的元信息（如 `{"type":"novel"}`），保留在响应 `url` /
  `baseUrl` 里给规则读取，不参与解码。
- 支持 `;base64` 与原文（percent-encoded）两种形式，不做 charset 转换。

### 已知限制

- `data:` 内联数据只处理 `;base64` 与原文两种形式，不做 charset 转换。
- 异步改写是源码级的：若宿主调用被写在模板字符串插值或非 `async` 回调里，会退化为
  同步语义（拿不到结果），这类写法需要书源自身适配。

## 已知限制

- `createAsymmetricCrypto` / `createSign` 采用纯 Dart 实现（pointycastle），行为对齐
  hutool：
  - 密钥格式：X.509 `SubjectPublicKeyInfo`、PKCS#1 `RSAPublicKey`、PKCS#8
    `PrivateKeyInfo`、PKCS#1 `RSAPrivateKey`，自动识别；可带 PEM 头尾与换行，也可传入
    base64 或 hex，或 DER 字节数组。
  - `transformation` 支持 `RSA`、`RSA/ECB/PKCS1Padding`、`RSA/None/NoPadding`、
    `RSA/ECB/OAEPWithSHA-1|224|256|384|512AndMGF1Padding`（MGF1 摘要与主摘要一致）。
  - 解密默认使用私钥（与 hutool 一致），显式传 `usePublicKey=true` 才用公钥。
  - `createSign` 支持 `MD5/SHA1/SHA224/SHA256/SHA384/SHA512withRSA`、对应
    `withRSA/PSS` 变体与 `NONEwithRSA`（PKCS#1 v1.5 裸签名）。
  - 不支持的算法（如 EC 系列）在 `setPrivateKey`/`setPublicKey` 阶段抛
    `FormatException`，不会静默返回空值。
- `getVerificationCode` 未集成 OCR，返回空字符串。
- `htmlFormat` 不做 Jsoup 级别的重排版，原样返回标记。
- `source.evalJS` 的返回值不可同步取得（异步执行）。
- 文件类 API 限定在应用缓存沙箱目录内。
## 线上自测注意

- **`flutter_test` 会把 `dart:io` 的 `HttpClient` 换成 mock**，所有真实网络请求
  都返回 `400` + 空响应头 + 空 body。写真实链路探针时必须在 `setUp` 里
  `HttpOverrides.global = null;`，否则会误判成「接口拦截」或「签名/请求头不对」。
- 这类书源可用书源自带的 `getTempToken`（`/user/temp`）申请临时 token：
  `GET https://www.example-source.test/user/temp?id=<16位hex>&pw1=..&pw2=..&pw3=..&account_id=0`，
  返回的 `data.token` 绑定该 `androidId`，请求时需同时带
  `authorization: Bearer <token>` 与 `x-android-id: <id>`。
