# SpatialAudioMultiHook (iOS arm64 `.dylib`)

ตัวประมวลผลเสียง Spatial Audio แบบเรียลไทม์สำหรับ iOS (`arm64`, iOS 15.0+) ที่จำลองการทำงานของ **HeSuVi (`#2.0.0.1`) บน PC** จากไฟล์ `Apple_Pro2_Stereo.wav` (`48 kHz`, 14 แชนเนล, `8,400 samples` ครบไม่ตัดหาง) พร้อมระบบ **Single-Winner Multi-Pipeline Hook** เพื่อจับท่อเสียงหลักของแอปโดย **ไม่ทับไลน์กัน**

## จุดเด่นหลัก

1. **ตรงกับ HeSuVi บน PC มากที่สุด**
   - ใช้สูตร `matrix.txt` + 14-channel convolution (`hesuvi.txt`) + `mix.txt` ของ HeSuVi PC แท้ๆ ยุบรวมเชิงเส้นเป็น True-Stereo 4 แชนเนล (`LL`, `LR`, `RL`, `RR`) ด้วยความคลาดเคลื่อนระดับ `1e-7`
   - ใช้ IR ครบ 8,400 samples แบ่งประมวลผลเป็นบล็อกละ 128 เฟรม ส่วนต้นคำนวณ FIR โดยตรง ส่วนหางใช้ FFT 256 จุดที่เขียนใน C++ เพื่อรักษาตำแหน่งเวลาของสัญญาณ
   - Headroom เริ่มต้น `-2.5 dB` และ soft clipper เหนือ ±0.985
   - สร้างได้ 2 โหมด:
     - `SpatialDSP_ApplePro2_Matrix.dylib`: โหมด **Matrix Upmix** (ตรงกับ HeSuVi บน PC เมื่อเปิด Stereo Upmix)
     - `SpatialDSP_ApplePro2_Front.dylib`: โหมด **Front 1:1** (ตรงกับ HeSuVi บน PC เมื่อปิด Upmix ใช้เฉพาะ `FL/FR`)

2. **ระบบ Single-Winner Multi-Pipeline Hook (ไม่ทับไลน์กัน)**
   - ติดตั้ง Hook ครอบคลุม 3 ท่อเสียงหลักของแอป iOS:
     1. **AudioUnit / AUGraph / AVAudioEngine** (`RemoteIO` และ `VoiceProcessingIO`) — ผ่าน import rebinding ของโปรเจกต์ (`AudioUnitRender`, `AudioUnitAddRenderNotify`, `AudioUnitSetProperty`, `AUGraphSetNodeInputCallback`, `AudioUnitInitialize`, `AudioComponentInstanceDispose`)
     2. **AudioQueue (Linear PCM)** — ผ่าน import rebinding ของโปรเจกต์ (`AudioQueueNewOutput*`, `AudioQueueEnqueueBuffer*`, `AudioQueueDispose`)
     3. **AVPlayer / AVQueuePlayer** — ผ่าน ObjC Swizzling แนบ `MTAudioProcessingTap` (ข้าม FairPlay DRM และรายการที่มี `audioMix` เดิมอัตโนมัติ)
   - **Exclusive Winner Lock (`PipelineCoordinator`):** ท่อไหนที่ได้รับเสียงจริงก่อนจะเป็น **ท่อหลักเพียงท่อเดียว** ท่ออื่นทั้งหมดจะปล่อยผ่าน (Bypass) อัตโนมัติทันที และหากท่อหลักปิดสตรีมหรือเงียบเกิน `1.5 วินาที` ระบบจะปลดล็อกให้ท่อใหม่รับช่วงต่อได้โดยไม่ชนกัน

3. **Auto-Bypass อุปกรณ์แบบ Lock-Free**
   - ฟัง `AVAudioSessionRouteChangeNotification` แล้วเก็บสถานะใน `std::atomic<uint64_t>` (ไม่เรียก ObjC บนเธรดเสียงจริง)
   - ทำงานเฉพาะเมื่อต่อ **หูฟังมีสาย, Bluetooth A2DP/LE หรือ USB DAC** และข้ามอัตโนมัติเมื่อออก **ลำโพงเครื่อง, Receiver, CarPlay, AirPlay, HDMI, Bluetooth HFP หรือโหมด Voice/Video Call**

4. **ระบบ 10-Band Graphic EQ + UI ในแอป (เปิด/ปิดแยกกับ Spatial ได้)**
   - **Hook API:** ดักจับทั้ง Mach-O symbol table (รวมถึงเฟรมเวิร์กที่ `dlopen` ทีหลัง) และการเรียกผ่าน `dlsym` โดยไม่ต้องพึ่ง Substrate/ElleKit
   - **ASBD Inspection ครบถ้วน:** ตรวจสอบ `AudioStreamBasicDescription` รองรับทั้ง **Mono / Stereo**, รูปแบบ **Float32 / Int16 / Int32** และการจัดเรียง **Interleaved / Non-Interleaved** (ส่วน Spatial ทำงานเฉพาะ Stereo 44.1 / 48 kHz และ EQ ทำงานได้ตั้งแต่ 8 kHz – 192 kHz)
   - **10-Band Peaking EQ ด้วย biquad ใน C++:** ย่านความถี่มาตรฐาน `31 Hz, 62 Hz, 125 Hz, 250 Hz, 500 Hz, 1 kHz, 2 kHz, 4 kHz, 8 kHz, 16 kHz` ปรับได้ `-12 dB` ถึง `+12 dB` คำนวณด้วยความละเอียดแบบ double บน arm64
   - **Auto-Preamp + Soft Clipper:** เปิด Auto-Preamp ลดเกนอัตโนมัติตามแบนด์ที่บวกสูงสุด (หรือสลับปรับ Preamp เอง `-12 dB` ถึง `+12 dB`) ร่วมกับ Soft Clipper `±0.985f` กันเสียงแตก
   - **Presets สำเร็จรูป:** `Flat`, `Bass Boost`, `Vocal`, `V-Shape`, `Treble Boost`, `Pro 2 Warm`, `Late Night` และ `Custom`
   - **หน้าต่างควบคุมในแอป (`EQUIOverlay`):** มีปุ่มลอยลากย้ายตำแหน่งได้ (และกดซ่อนปุ่มลอยได้) หรือ **แตะ 3 นิ้วพร้อมกัน (3-finger tap)** ที่ใดก็ได้บนหน้าจอเพื่อเปิด/ปิดเมนู EQ — บันทึกค่าอัตโนมัติลง `NSUserDefaults` (สามารถปิด UI ตอนคอมไพล์ได้ด้วย `ENABLE_EQ_UI=0`)

## วิธี Build เป็นไฟล์ `.dylib`

### วิธีที่ 1: ใช้ GitHub Actions (แนะนำ — ไม่ต้องมีเครื่อง Mac)
1. แตกไฟล์ `.zip` นี้แล้วอัปโหลดขึ้น GitHub Repository ของคุณ
2. เปิดแท็บ **Actions** -> เลือก workflow **Build iOS Spatial Audio dylib** -> กด **Run workflow** (ปรับค่า `headroom_db` ได้ เช่น `-2.5f`, `-4.0f`, หรือ `0.0f`)
3. ดาวน์โหลดไฟล์ `SpatialDSP_ApplePro2_Matrix.dylib` และ `SpatialDSP_ApplePro2_Front.dylib` จากส่วน **Artifacts**

### วิธีที่ 2: คอมไพล์บนเครื่อง Mac
```bash
make test test-images
make all
```

เปิด diagnostics ด้วย `make all ENABLE_AUDIO_DIAGNOSTICS=1` หรือเลือก **Log audio API counters** ใน Actions แล้วกรอง Console ด้วย `SpatialAudio` และเปิด Info messages ตัวนับรายงานชื่อ API และจำนวนครั้งทุก 5 วินาที

ตัวโหลดตรวจ image เดิมและ image ที่โหลดภายหลังผ่าน `_dyld_register_func_for_add_image` ภายในโปรเซสที่โหลด dylib การผูกใหม่ใช้ได้กับ import slot ที่ระบบอนุญาตให้แก้ไข การเรียกโดยตรงภายใน binary, authenticated slot และหน้าหน่วยความจำที่ระบบล็อกอาจไม่ปรากฏในตัวนับ

AVPlayerItem ใช้ tap เมื่อโหลดสถานะการป้องกันสำเร็จและเป็นสื่อที่เปิดให้เข้าถึง PCM สำหรับ HLS แบบ clear การใช้ mixed-track tap ต้องใช้ทั้ง SDK และระบบ iOS 27 ขึ้นไป เวอร์ชันก่อนหน้าใช้ per-track tap ของ file-based assets เสียงที่เล่นผ่าน FairPlay ใช้การเล่นตามปกติของ AVFoundation

### วิธีเปลี่ยนไฟล์ HRIR `.wav` ในอนาคต
```bash
python3 tools/wav_to_ir.py path/to/your_14ch_hesuvi.wav src/ir_data.h
make all
```

## การใช้งานกับ YouTube Music iOS

เส้นทางเสียงของ YouTube Music อาจต่างกันตามเวอร์ชันและชนิดสื่อ เปิด diagnostics เพื่อดูว่าการเล่นครั้งนั้นเรียก AudioUnit, AudioQueue หรือ AVPlayer tap และดู `TapProcess` คู่กับ `TapSourceError` เพื่อตรวจว่า AVFoundation เรียก tap และมีข้อผิดพลาดขณะดึงเสียงหรือไม่

### วิธีติดตั้ง (Inject `.dylib`)
1. เลือกไฟล์ `.dylib` ที่ต้องการเพียง **1 ไฟล์** (`SpatialDSP_ApplePro2_Matrix.dylib` หรือ `SpatialDSP_ApplePro2_Front.dylib`)
2. นำไป Inject เข้าไฟล์ `.ipa` ของ YouTube Music ด้วยเครื่องมือ Sideload/Sign ที่รองรับ (เช่น Sideloadly, ESign, Feather หรือ LiveContainer) หรือติดตั้งผ่านเครื่อง Jailbreak
3. ต่อ **หูฟังมีสาย, Bluetooth (A2DP/LE) หรือ USB DAC** แล้วเปิดเพลงทดสอบ (หากฟังผ่านลำโพงเครื่อง ระบบจะ Bypass อัตโนมัติ)

### เงื่อนไขที่อาจทำให้ระบบ Bypass บน YouTube Music iOS
| กรณี | สาเหตุในโค้ดปัจจุบัน | พฤติกรรมที่เกิดขึ้น |
| :--- | :--- | :--- |
| ไม่ได้ต่อหูฟัง | `RouteMonitor` อนุญาตเฉพาะหูฟังมีสาย, Bluetooth A2DP/LE และ USB DAC | ปล่อยเสียงผ่านปกติ (Bypass) |
| แอปส่งเสียงผ่าน `AVSampleBufferAudioRenderer` | ยังไม่มี Hook สำหรับ `AVSampleBufferAudioRenderer` ในเวอร์ชันนี้ | ปล่อยเสียงผ่านปกติ (Bypass) |
| ส่งเสียงบีบอัด (Compressed AAC) เข้า `AudioQueue` | `HookAudioQueue` ประมวลผลเฉพาะ Linear PCM แบบ Interleaved (`inNumPacketDescs == 0`) | ปล่อยเสียงผ่านปกติ (Bypass) |
| เล่นผ่าน `AVPlayer` ที่มี `audioMix` เดิม หรือติด DRM | `HookAVPlayer` ข้ามรายการที่ `item.audioMix != nil` หรือ `hasProtectedContent == YES` | ปล่อยเสียงผ่านปกติ เพื่อกันแอปแครชหรือเสียงเงียบ |
| PCM แบบ mono หรืออัตราอื่นในช่วง 8–192 kHz | Spatial ใช้กับ stereo ที่ 44.1 หรือ 48 kHz ส่วน EQ รองรับ mono และ stereo | หากเปิด EQ ระบบยังประมวลผล EQ ได้ |

## ข้อจำกัดของ iOS Sandbox
- สตรีมเสียงที่เข้ารหัส **FairPlay DRM** (เช่น Apple Music DRM, Netflix DRM), เสียงใน **WKWebView** (รันแยกโปรเซส), และ **Compressed AudioQueue** ที่ส่งไปถอดรหัสใน `mediaserverd` จะถูกปล่อยผ่านตามปกติเพื่อไม่ให้เสียงเงียบหรือแอปแครช
