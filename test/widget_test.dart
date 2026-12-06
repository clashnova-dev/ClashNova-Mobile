import 'package:flutter_test/flutter_test.dart';
import 'package:airport_mobile/main.dart';

void main() {
  testWidgets('显示首页品牌与订阅入口', (tester) async {
    await tester.pumpWidget(const AirportApp());
    expect(find.text('ClashNova'), findsWidgets);
    expect(find.text('订阅'), findsWidgets);
    expect(find.text('连接'), findsWidgets);
  });
}
