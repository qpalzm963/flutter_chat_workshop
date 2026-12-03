// 狀態列舉已經在 message_status.dart（sending / sent / failed）

/// 一則聊天訊息。第 1 堂只需要這三個欄位，之後幾堂會慢慢長大。
// TODO(第 4 堂) ① Message 加三個欄位：clientMsgId、status、seq
//   提示：seq 在拿到回條之前是 null。狀態列舉已經在 message_status.dart。
//        Message 是不可變的（欄位都是 final），改狀態時要產生新的一份，所以也要加一個 copyWith。
class Message {
  const Message({required this.sender, required this.text, required this.ts});

  final String sender;
  final String text;

  /// 毫秒時間戳（顯示用）
  final int ts;
}
