# SpatialAudioMultiHook (iOS arm64 `.dylib`)

ตัวประมวลผลเสียง Spatial Audio + 10-Band EQ แบบเรียลไทม์สำหรับ iOS (`arm64`, iOS 15.0+) ที่จำลองการทำงานของ **HeSuVi (`#2.0.0.1`) บน PC** จากไฟล์ `Apple_Pro2_Stereo.wav` (`48 kHz`, 14 แชนเนล, `8,400 samples` ครบไม่ตัดหาง) พร้อมระบบ **Single-Winner 5-Pipeline Hook** (รวม `AVSampleBufferAudioRenderer` + `AudioUnitBridge`), โหลด **Custom HRIR `.wav`** และ **หน้าต่างควบคุมในแอปแบบ 2 แท็บ (Spatial & 10-Band EQ)** ในไฟล์ `.dylib` เดียว (`SpatialDSP_ApplePro2.dylib`)

## จุดเด่นหลัก

1. **ตรงกับ HeSuVi บน PC และปรับจูนได้แบบเรียลไทม์ในไฟล์ `.dylib` เดียว**
   - ใช้สูตร `matrix.txt` + 14-channel convolution (`hesuvi.txt`) + `mix.txt` ของ HeSuVi PC แท้ๆ ยุบรวมเชิงเส้นเป็น True-Stereo 4 แชนเนล (`LL`, `LR`, `RL`, `RR`) ด้วยความคลาดเคลื่อนระดับ `< 2e-6`
   - รวมทั้งโหมด **Matrix (Upmix)** (ค่าเริ่มต้น) และ **Front (1:1)** ไว้ใน `SpatialDSP_ApplePro2.dylib` เดียว สลับได้ทันทีในแอปแบบ lock-free
   - ใช้ IR ครบ 8,400 samples แบ่งประมวลผลเป็นบล็อกละ 128 เฟรม ส่วนต้นคำนวณ FIR โดยตรง ส่วนหางใช้ FFT 256 จุดใน C++ เพื่อรักษาตำแหน่งเวลาของสัญญาณ
   - ปรับแต่งเสียงสดได้ทันทีพร้อมตัวกรองลดเสียงกระตุก (one-pole smoothing):
     - **Spatial Mix (`0% – 100%`)**: ผสมสัญญาณ Dry/Wet (ที่ `0%` คงความดังเดิม 1:1)
     - **Output Gain (`-6.0 dB` ถึง `+4.0 dB`)**: ค่าเริ่มต้น `-2.5 dB` พร้อม soft clipper เหนือ `±0.985`
     - **Spatial Width (`50% – 180%`)**: ขยายหรือบีบเวทีเสียงแบบ Mid/Side บนสัญญาณ Spatial
   - **โหลดไฟล์ HRIR `.wav` เองได้ในแอป (`Custom .wav`)**: รองรับ `14-ch HeSuVi`, `4-ch True-Stereo` และ `2-ch Stereo` (16/24/32-bit PCM และ 32/64-bit IEEE Float) พร้อม resample อัตโนมัติเป็น 48 kHz & 44.1 kHz และจำไฟล์ไว้ข้ามการเปิดแอปใหม่

2. **ระบบ Single-Winner 5-Pipeline Hook (ไม่ทับไลน์กัน)**
   - ติดตั้ง Hook ครอบคลุมท่อเสียงหลักของแอป iOS ครบ 5 เส้นทาง:
     1. **AudioUnit / AUGraph / AVAudioEngine** (`RemoteIO` และ `VoiceProcessingIO`) — ผ่าน Mach-O import rebinding
     2. **AudioQueue (Linear PCM)** — ผ่าน Mach-O import rebinding
     3. **AVPlayer / AVQueuePlayer** — ผ่าน ObjC Swizzling แนบ `MTAudioProcessingTap` (ข้าม FairPlay DRM และรายการที่มี `audioMix` เดิมอัตโนมัติ)
     4. **AVSampleBufferAudioRenderer** — ผ่าน ObjC Swizzling รองรับทั้ง Linear PCM และถอดรหัสสตรีมบีบอัด (AAC / HE-AAC / Opus / MP3) ผ่าน `AudioConverter`
     5. **AudioUnitBridge (`Force Bridge`)** — ส่งเสียงจาก `AVSampleBufferAudioRenderer` ผ่าน `RemoteIO` ความหน่วงต่ำ (ซิงก์เวลาตาม `CMTimebase` ของแอป และตัดเสียงออกเฉพาะเมื่อฟังผ่านหูฟัง)
   - **Exclusive Winner Lock (`PipelineCoordinator`):** ท่อที่ได้รับเสียงจริงก่อนจะเป็น **ท่อหลักเพียงท่อเดียว** ท่ออื่นจะ Bypass อัตโนมัติ และปลดล็อกให้ท่อใหม่รับช่วงต่อทันทีเมื่อปิดสตรีม เปลี่ยน Hook Mode หรือเงียบเกิน `1.5 วินาที`
   - เลือกโหมด Hook ได้ในแอป: **Auto**, **Force Bridge**, หรือ **Custom** (เลือกเปิด/ปิดทีละท่อ)

3. **Auto-Bypass อุปกรณ์แบบ Lock-Free**
   - ฟัง `AVAudioSessionRouteChangeNotification` แล้วเก็บสถานะใน `std::atomic` (ไม่เรียก ObjC บนเธรดเสียงจริง)
   - ทำงานเฉพาะเมื่อต่อ **หูฟังมีสาย, Bluetooth A2DP/LE หรือ USB DAC** และข้ามอัตโนมัติพร้อมแสดงสาเหตุเมื่อออก **ลำโพงเครื่อง, Receiver, CarPlay, AirPlay, HDMI, Bluetooth HFP หรือโหมด Voice/Video Call**

4. **ระบบ 10-Band Graphic EQ + Unified Overlay UI**
   - **ASBD Inspection ครบถ้วน:** รองรับ **Mono / Stereo**, **Float32 / Int16 / Int32** และ **Interleaved / Non-Interleaved** (Spatial ทำงานบน Stereo 44.1 / 48 kHz ส่วน EQ ทำงานได้ตั้งแต่ 8 kHz – 192 kHz แม้ปิด Spatial)
   - **10-Band Peaking EQ (double precision):** `31 Hz, 62 Hz, 125 Hz, 250 Hz, 500 Hz, 1 kHz, 2 kHz, 4 kHz, 8 kHz, 16 kHz` ปรับได้ `-12 dB` ถึง `+12 dB` พร้อม Auto-Preamp และ Presets (`Flat`, `Bass Boost`, `Vocal`, `V-Shape`, `Treble Boost`, `Pro 2 Warm`, `Late Night`, `Custom`)
   - **หน้าต่างควบคุมรวมในแอป (`OverlayUI`):**
     - ปุ่มลอยชิดขอบจอพร้อมไฟสถานะ (เขียว = ทำงาน, ส้ม = Bypass, เทา = ปิด), จางอัตโนมัติเมื่อไม่ได้แตะ, กดค้างเพื่อสลับเปิด/ปิด Spatial ทันที และซ่อน/แสดงปุ่มได้ในเมนู
     - **แตะ 3 นิ้วพร้อมกัน (3-finger tap)** ที่ใดก็ได้บนหน้าจอเพื่อ **เปิด/ปิดหน้าต่างควบคุม (Control Panel)** ได้ทันทีแม้ตอนซ่อนปุ่มลอย
     - แบ่ง 2 แท็บชัดเจน (**Spatial** และ **10-Band EQ**) บันทึกค่าอัตโนมัติลง `NSUserDefaults` (ปิด UI ตอนคอมไพล์ได้ด้วย `ENABLE_OVERLAY_UI=0`)

## วิธี Build เป็นไฟล์ `.dylib`

### วิธีที่ 1: ใช้ GitHub Actions (แนะนำ — ไม่ต้องมีเครื่อง Mac)
1. Push โค้ดขึ้น GitHub Repository (branch `2`, `main`, หรือ `master`)
2. เปิดแท็บ **Actions** -> เลือก workflow **Build iOS Spatial Audio dylib** (`.github/workflows/build.yml`) -> กด **Run workflow** (ปรับค่า `headroom_db` เริ่มต้นได้ เช่น `-2.5f`, `-4.0f`, หรือ `0.0f` และเลือกเปิด `diagnostics` ได้)
3. ดาวน์โหลดไฟล์ **`SpatialDSP_ApplePro2.dylib`** จากส่วน **Artifacts** (`SpatialDSP-ApplePro2-iOS-arm64`)

### วิธีที่ 2: คอมไพล์บนเครื่อง Mac
```bash
make test test-images
make all
```

เปิด diagnostics ด้วย `make all ENABLE_AUDIO_DIAGNOSTICS=1` แล้วกรอง Console ด้วย `SpatialAudio` (Info messages)

### วิธีเปลี่ยนไฟล์ HRIR `.wav` เริ่มต้นในตัว `.dylib`
```bash
python3 tools/wav_to_ir.py path/to/your_14ch_hesuvi.wav src/ir_data.h
make all
```

## การใช้งานกับ YouTube Music / Spotify iOS

1. นำไฟล์ `SpatialDSP_ApplePro2.dylib` ไป Inject เข้าไฟล์ `.ipa` ด้วยเครื่องมือ Sideload/Sign ที่รองรับ (เช่น Sideloadly, ESign, Feather, SideStore หรือ LiveContainer) หรือติดตั้งผ่าน Jailbreak
2. ต่อ **หูฟังมีสาย, Bluetooth (A2DP/LE) หรือ USB DAC** แล้วเปิดเพลงทดสอบ (หากฟังผ่านลำโพงเครื่อง ระบบจะ Bypass อัตโนมัติ)
3. แตะปุ่มลอย หรือ **แตะ 3 นิ้วพร้อมกัน** เพื่อสลับโหมด `Matrix`/`Front`, ปรับ Mix/Width/Gain, ปรับ 10-Band EQ, หรือทดลองโหมด `Force Bridge` สำหรับ YouTube Music (หากสตรีมเล่นผ่าน `AVSampleBufferAudioRenderer`)

## ข้อจำกัดของ iOS Sandbox
- สตรีมเสียงที่เข้ารหัส **FairPlay DRM** (เช่น Apple Music DRM, Netflix DRM), เสียงใน **WKWebView** (รันแยกโปรเซส), และ **Compressed AudioQueue** ที่ถอดรหัสใน `mediaserverd` จะถูกปล่อยผ่านตามปกติเพื่อไม่ให้เสียงเงียบหรือแอปแครช
