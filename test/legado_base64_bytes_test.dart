import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_js_engine.dart';

/// `Base64.getEncoder().encodeToString()` 只接受 byte[]。
/// 书源把 `ByteArrayOutputStream.toByteArray()`（JS 数组）直接喂进去时，
/// 不能按 `String(arr)` 编码——那会得到「-115,-114,… 这串文本的 base64」。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<String> run(String js) async {
    final engine = LegadoJsEngine(
      httpClient: LegadoHttpClient(client: http.Client()),
    );
    final out = await engine.eval(
      js,
      LegadoJsContext(
        source: LegadoBookSource.parseJsonText(
          '{"bookSourceName":"x","bookSourceUrl":"https://legado.example.test"}',
        ).first,
        baseUrl: 'https://legado.example.test',
      ),
    );
    return out?.toString() ?? '';
  }

  test('encodeToString(字节数组) 按字节编码', () async {
    final out = await run('''
(function(){
  var g = new Packages.java.io.ByteArrayOutputStream();
  g.write(0xFF); g.write(0xFE); g.write(0x03);
  var arr = g.toByteArray();
  return String(Packages.java.util.Base64.getEncoder().encodeToString(arr)) + '|' + String(arr.join(','));
})()
''');
    // 0xFF 0xFE 0x03 -> "//4D"
    expect(out.split('|').first, '//4D');
    expect(out.split('|')[1], '-1,-2,3');
  });

  test('encodeToString(普通字符串) 保持原语义', () async {
    final out = await run('''
(function(){
  return String(Packages.java.util.Base64.getEncoder().encodeToString('abc'));
})()
''');
    expect(out, 'YWJj');
  });

  test('解码回来的字节再编码可还原', () async {
    final out = await run('''
(function(){
  var raw = '\u0000\u00ff\u0010';
  var enc = String(Packages.java.util.Base64.getEncoder().encodeToString(raw));
  var dec = Packages.java.util.Base64.getDecoder().decode(enc);
  var g = new Packages.java.io.ByteArrayOutputStream();
  g.writeBytes(dec);
  var arr = g.toByteArray();
  return enc + '|' + String(arr.join(','));
})()
''');
    expect(out.split('|')[1], '0,-1,16');
  });
}