import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/legado_fq_senc.dart';

/// 番茄 `x-argus` 的分组加密（书源 `FQ_srk` / `FQ_sEnc`）原生实现的对拍。
///
/// 期望值全部取自书源自带的 JS 实现（同一份 `FQ_SK`、同一套 72 轮 Feistel），
/// 一位不对服务端就会判签名非法，表现为正文空响应。
void main() {
  const keyHex = 'fc78e0a9657a0c748ce51559903ccf03510e51d3cff232d71343e88a321c5304';
  final key = _hexToLatin1(keyHex);

  String block(List<int> bytes) => String.fromCharCodes(bytes);

  String hex(String s) => s
      .codeUnits
      .map((c) => c.toRadixString(16).padLeft(2, '0'))
      .join();

  test('native block cipher matches the book-source JS output', () {
    final cases = <String, String>{
      block('0123456789abcdef'.codeUnits):
          '9c22638351c3ad2820dbf0f4d5dfa50b',
      block(List<int>.filled(16, 0)): '6d09907d889d9d030c8fabbd84699cf9',
      block(List<int>.filled(16, 0xFF)): '009438b4ed060ec017692e59de93311d',
      // 非 latin1 码点：书源 `FQ_r64` 不做 `& 0xFF`，高位会溢到相邻字节上。
      block(List<int>.generate(12, (i) => 20013 + (i % 3))):
          '93a1c147697007d7c758480fb7ef126f',
      block(List<int>.generate(16, (j) => (4 * 37 + j * 11) & 0xFF)):
          '2fd8a41713c9d508f995ef9fc91835cf',
    };
    cases.forEach((input, expected) {
      expect(
        hex(LegadoFqSenc.encryptBlock(input, key)),
        expected,
        reason: 'input=${hex(input)}',
      );
    });
  });

  test('ECB over a whole string equals block-by-block encryption', () {
    final text = List<String>.generate(48, (i) => hex(_hexToLatin1('0123456789abcdef'))).join();
    final ecb = hex(LegadoFqSenc.encryptEcb(text, key));
    final manual = StringBuffer();
    for (var off = 0; off < text.length; off += 16) {
      manual.write(hex(LegadoFqSenc.encryptBlock(text.substring(off, off + 16), key)));
    }
    expect(ecb, manual.toString());
  });
}

String _hexToLatin1(String hex) {
  final out = StringBuffer();
  for (var i = 0; i + 1 < hex.length; i += 2) {
    out.writeCharCode(int.parse(hex.substring(i, i + 2), radix: 16));
  }
  return out.toString();
}
