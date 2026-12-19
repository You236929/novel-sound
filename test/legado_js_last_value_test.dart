import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/legado_js_last_value.dart';

/// 专门验证「脚本最后一个表达式即返回值」的改写（Rhino 语义）。
///
/// 真实书源 `✿DEMO四合一（示例）✿` 的 `ruleContent.content` 就是以 `if/else`
/// 块收尾的，书源作者依赖脚本值返回正文。
void main() {
  group('injectReturn', () {
    test('末尾是 if/else 块时，每个分支都补 return', () {
      const code = '''var type = info.type
if (type == 'novel') {
  data.content
} else if (type == 'comic') {
  data.images
} else {
  data.audio
}''';
      final out = LegadoJsLastValue.injectReturn(code);
      expect(out, contains('return data.content'));
      expect(out, contains('return data.images'));
      expect(out, contains('return data.audio'));
    });

    test('声明语句 + if 链（无分号）也能改写', () {
      const code = '''var data = (await requestApiUrl(url, { a: 1 }, this))
if (type == 'novel') {
  data.content
} else if (type == 'comic') {
  data.originalImages.map(x => `<img src="\${x}">`).join('\\n')
}''';
      final out = LegadoJsLastValue.injectReturn(code);
      expect(out, contains('return data.content'));
      expect(out, contains('return data.originalImages.map'));
      // 模板字符串里的 `${...}` 不能被动过
      expect(out, contains('`<img src="\${x}">`'));
    });

    test('分支体里还有语句时，只给最后一条补 return', () {
      const code = '''if (a) {
  var x = 1
  if (b) {
    x + 1
  } else {
    x + 2
  }
} else {
  'none'
}''';
      final out = LegadoJsLastValue.injectReturn(code);
      expect(out, contains('return x + 1'));
      expect(out, contains('return x + 2'));
      expect(out, contains("return 'none'"));
      expect(out, isNot(contains('return var x')));
    });

    test('末尾是普通表达式时直接补 return', () {
      expect(
        LegadoJsLastValue.injectReturn('var a = 1\nchaps'),
        contains('return chaps'),
      );
    });

    test('末尾是函数声明等无法求值语句时保持原样', () {
      const code = 'var a = 1\nfunction f() { return a }';
      expect(LegadoJsLastValue.injectReturn(code), code);
    });

    test('字符串里的 if/else 不参与改写', () {
      const code = """var s = 'if (a) { b } else { c }'
s""";
      final out = LegadoJsLastValue.injectReturn(code);
      expect(out, contains('return s'));
      expect(out, contains("'if (a) { b } else { c }'"));
    });

    test('真实书源 content 规则片段（视频分支里的 try/catch 不阻塞改写）', () {
      const code = '''let chapId = java.hexDecodeToString(result)
let info = JSON.parse(baseUrl.slice(baseUrl.indexOf('{')))
let type = info.type

if (type == 'video') {
  let options = { headers: { "Referer": "https://www.site16.test" } }
  try {
    java.openVideoPlayer('x', '视频播放器', false)
  } catch {
    java.startBrowser('y', '视频播放器')
  }
  `【刷新正文】播放视频`
} else {
  let data = requestApiUrl(`/\${type}/chap`, { novelId: info.novelId }, this)
  if (type == 'novel') {
    data.content
  } else if (type == 'comic') {
    data.originalImages.map(x => `<img src="\${x}">`).join('\\n')
  } else if (type == 'audio') {
    data.originUrl
  }
}''';
      final out = LegadoJsLastValue.injectReturn(code);
      expect(out, contains('return data.content'));
      expect(out, contains('return data.originUrl'));
      expect(out, contains('return `【刷新正文】播放视频`'));
    });

    test('分支体以整行注释结尾时，注释之后的那行才是脚本值', () {
      const code = '''if (type == 'audio') {
  //java.log(JSON.stringify(data))
  getFileUrl(data.originUrl, this)
}''';
      final out = LegadoJsLastValue.injectReturn(code);
      expect(out, contains('return getFileUrl(data.originUrl, this)'));
      expect(out, isNot(contains('return //')));
    });

    test('提示语与真正的值两行连写（无分号）时返回最后一行', () {
      const code = '''if (type == 'video') {
  videoM3U8Url = resolve()
  `【刷新正文】播放视频\n链接：\${videoM3U8Url}`
  videoM3U8Url
}''';
      final out = LegadoJsLastValue.injectReturn(code);
      expect(out, contains('return videoM3U8Url'));
      expect(out, isNot(contains('return `【刷新正文】')));
    });
  });
}