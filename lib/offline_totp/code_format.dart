/// Display grouping for a numeric TOTP code: 6 as 3+3, 8 as 4+4, 9 as 3+3+3,
/// 10 as 5+5. 7 stays unspaced, matching what shipped with seven-digit
/// support. Anything else (placeholders, padded fixtures) is returned
/// unchanged. Codes only ever hold digits, so no validation here.
String spacedCode(String code) {
  switch (code.length) {
    case 6:
      return '${code.substring(0, 3)} ${code.substring(3)}';
    case 7:
      return code;
    case 8:
      return '${code.substring(0, 4)} ${code.substring(4)}';
    case 9:
      return '${code.substring(0, 3)} ${code.substring(3, 6)} ${code.substring(6)}';
    case 10:
      return '${code.substring(0, 5)} ${code.substring(5)}';
    default:
      return code;
  }
}
