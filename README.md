# pubg47-gorilla

PUBG Mobile 4.7 (UE4) iOS arm64 overlay dylib — ESP + Aimbot + menu nổi.

- `Tweak.mm` — toàn bộ source (offset lấy từ SDK 4.7, GWorld dò động trong `__DATA`).
- `inject.py` — chèn `pubg47.dylib` vào IPA đã giải mã.
- Actions `build-pubg47` — build bằng Xcode iphoneos SDK, xuất artifact `pubg47_gorilla_artifact`.

## Dùng nhanh

1. Tải artifact `pubg47_gorilla_artifact`, giải nén lấy `pubg47.dylib` + `inject.py`.
2. `pip3 install lief`
3. `python3 inject.py PUBG_4.7_decrypted.ipa pubg47.dylib gorilla47.ipa`
4. Đưa `gorilla47.ipa` qua ESign → ký → cài. Không tick mục xoáplugins/dylibs; bật sign-all-dylibs nếu có.
5. Mở game, chờ 2–2.5s, nút **G** góc trái trên mở panel.
