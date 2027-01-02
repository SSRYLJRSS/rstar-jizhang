// 最小 ZIP 字节构造（仅中央目录 + EOCD），供 BackupFileSniffer 只读嗅探测试使用。
import 'dart:convert';
import 'dart:typed_data';

void _u16(Uint8List data, int offset, int value) {
  data[offset] = value & 0xff;
  data[offset + 1] = (value >> 8) & 0xff;
}

void _u32(Uint8List data, int offset, int value) {
  data[offset] = value & 0xff;
  data[offset + 1] = (value >> 8) & 0xff;
  data[offset + 2] = (value >> 16) & 0xff;
  data[offset + 3] = (value >> 24) & 0xff;
}

/// 构造一个只含目录条目名的最小 ZIP（无压缩数据，嗅探器不解析本地文件头）。
Uint8List buildTestZip(List<String> entryNames) {
  final localHeader = Uint8List(30);
  localHeader[0] = 0x50;
  localHeader[1] = 0x4b;
  localHeader[2] = 0x03;
  localHeader[3] = 0x04;
  final central = BytesBuilder(copy: false);
  for (final name in entryNames) {
    final nameBytes = utf8.encode(name);
    final header = Uint8List(46);
    header[0] = 0x50;
    header[1] = 0x4b;
    header[2] = 0x01;
    header[3] = 0x02;
    _u16(header, 28, nameBytes.length);
    central.add(header);
    central.add(nameBytes);
  }
  final cd = central.toBytes();
  final eocd = Uint8List(22);
  eocd[0] = 0x50;
  eocd[1] = 0x4b;
  eocd[2] = 0x05;
  eocd[3] = 0x06;
  _u16(eocd, 10, entryNames.length);
  _u32(eocd, 12, cd.length);
  _u32(eocd, 16, localHeader.length);
  return (BytesBuilder(copy: false)
        ..add(localHeader)
        ..add(cd)
        ..add(eocd))
      .toBytes();
}
