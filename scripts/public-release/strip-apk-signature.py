#!/usr/bin/env python3
"""拿掉 APK 的簽章區塊，得到未簽名的 APK。用法：strip-apk-signature.py <輸入.apk> <輸出.apk>

建置的機器沒有發佈金鑰，Gradle 會用當場產生的 debug 金鑰簽；這裡把它拿掉，交給簽章工作的檔案不帶任何簽章，簽完也只會有
發佈金鑰一位簽署者。v2、v3 的簽章都在壓縮檔內容與中央目錄之間的「APK Signing Block」裡，拿掉它、把中央目錄的位置改回來
就是簽名前的檔案，壓縮檔內容一個位元組都不動（對齊也不變）。
有 v1 簽章（META-INF 裡的檔案）或不認得的區塊時停止，不猜。
"""
import re
import struct
import sys
import zipfile

MAGIC = b'APK Sig Block 42'
KNOWN_BLOCKS = {
    0x7109871A: 'v2',
    0xF05368C0: 'v3',
    0x42726577: 'padding',
}


def fail(message):
    raise SystemExit(f'strip-apk-signature: {message}')


def main():
    if len(sys.argv) != 3:
        raise SystemExit('usage: strip-apk-signature.py INPUT.apk OUTPUT.apk')
    source, output = sys.argv[1:]
    with open(source, 'rb') as f:
        data = f.read()
    with zipfile.ZipFile(source) as zf:
        for name in zf.namelist():
            if re.fullmatch(r'META-INF/(MANIFEST\.MF|[^/]+\.(SF|RSA|DSA|EC))', name, re.IGNORECASE):
                fail(f'the APK has a v1 signature ({name})')

    end = data.rfind(b'PK\x05\x06')
    if end < 0 or end + 22 + struct.unpack_from('<H', data, end + 20)[0] != len(data):
        fail('no end of central directory')
    directory_size, directory = struct.unpack_from('<II', data, end + 12)
    if directory + directory_size != end or data[directory:directory + 4] != b'PK\x01\x02':
        fail('unexpected central directory')
    if data[directory - 16:directory] != MAGIC:
        fail('the APK has no signing block')
    size = struct.unpack_from('<Q', data, directory - 24)[0]
    start = directory - size - 8
    if start < 0 or struct.unpack_from('<Q', data, start)[0] != size:
        fail('broken signing block')
    at, limit = start + 8, directory - 24
    while at < limit:
        length, block = struct.unpack_from('<QI', data, at)
        if block not in KNOWN_BLOCKS:
            fail(f'unknown block 0x{block:08x} in the signing block')
        at += 8 + length
    if at != limit:
        fail('broken signing block')

    tail = bytearray(data[directory:])
    struct.pack_into('<I', tail, end - directory + 16, start)
    with open(output, 'wb') as f:
        f.write(data[:start])
        f.write(tail)
    with zipfile.ZipFile(output) as zf:
        broken = zf.testzip()
    if broken:
        fail(f'{broken} does not match its checksum after removing the signature')


main()
