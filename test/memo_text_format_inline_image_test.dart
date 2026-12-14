import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/format/memo_text_format.dart';

void main() {
  test('inserts a photo at the body cursor and keeps following text editable', () {
    const image = 'data:image/png;base64,AAAA';
    final controller = TextEditingController(text: '앞 문장\n이전 위치 다음 문장');
    addTearDown(controller.dispose);
    controller.selection = TextSelection.collapsed(
      offset: controller.text.indexOf('이전 위치') + '이전 위치'.length,
    );

    memoInsertInlineImageToken(controller, image);

    expect(
      controller.text,
      '앞 문장\n이전 위치\n![image]($image)\n 다음 문장',
    );
    expect(
      controller.text.substring(controller.selection.baseOffset),
      ' 다음 문장',
    );

    final value = controller.value;
    final continued = value.text.replaceRange(
      value.selection.baseOffset,
      value.selection.extentOffset,
      '사진 아래 계속',
    );
    expect(continued, '앞 문장\n이전 위치\n![image]($image)\n사진 아래 계속 다음 문장');
  });
}
