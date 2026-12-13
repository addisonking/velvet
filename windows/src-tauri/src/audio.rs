use crate::models::{AudioState, LevelsPayload};
use std::sync::atomic::AtomicBool;
use std::sync::Arc;

pub fn get_audio_state() -> AudioState {
    #[cfg(windows)]
    {
        imp::get_audio_state()
    }
    #[cfg(not(windows))]
    {
        AudioState::default()
    }
}

pub fn set_master_volume(volume: f32) -> Result<(), String> {
    let volume = if volume.is_finite() {
        volume.clamp(0.0, 1.0)
    } else {
        0.0
    };
    #[cfg(windows)]
    {
        imp::set_master_volume(volume).map_err(|e| e.message())
    }
    #[cfg(not(windows))]
    {
        let _ = volume;
        Ok(())
    }
}

pub fn select_audio_device(device_id: &str) -> Result<(), String> {
    #[cfg(windows)]
    {
        imp::select_audio_device(device_id).map_err(|e| e.message())
    }
    #[cfg(not(windows))]
    {
        let _ = device_id;
        Ok(())
    }
}

pub fn start_levels_monitor<F>(active: Arc<AtomicBool>, on_levels: F)
where
    F: Fn(LevelsPayload) + Send + Sync + 'static,
{
    #[cfg(windows)]
    {
        let _ = std::thread::Builder::new()
            .name("velvet-levels".into())
            .spawn(move || imp::levels_loop(active, on_levels));
    }
    #[cfg(not(windows))]
    {
        let _ = (active, on_levels);
    }
}

#[cfg_attr(not(windows), allow(dead_code))]
fn icon_for(name: &str, form_factor: u32) -> &'static str {
    let lower = name.to_lowercase();
    // EndpointFormFactor: Headphones = 3, Headset = 5, Handset = 6,
    // DigitalAudioDisplayDevice = 9.
    if lower.contains("airpods") {
        "airpods"
    } else if form_factor == 9 {
        "tv"
    } else if matches!(form_factor, 3 | 5 | 6)
        || lower.contains("headphone")
        || lower.contains("headset")
    {
        "headphones"
    } else if lower.contains("realtek") || lower.contains("internal") || lower.contains("laptop") {
        "laptop"
    } else {
        "speaker"
    }
}

// Five bands from a 256-sample Hann-windowed DFT evaluated at fixed
// frequencies. Plain arithmetic over a ring buffer, no allocation per frame.
const WINDOW: usize = 256;
const BANDS: [f32; 5] = [100.0, 320.0, 900.0, 2500.0, 7000.0];
// Music has far less energy up top; tilt the higher bands up a bit (dB).
const TILT_DB: [f32; 5] = [0.0, 3.0, 6.0, 9.0, 12.0];
const FLOOR_DB: f32 = -60.0;

#[cfg_attr(not(windows), allow(dead_code))]
struct Analyzer {
    ring: [f32; WINDOW],
    pos: usize,
    cos: [[f32; WINDOW]; 5],
    sin: [[f32; WINDOW]; 5],
    norm: f32,
    levels: [f32; 5],
    peak: f32,
    fresh: bool,
}

#[cfg_attr(not(windows), allow(dead_code))]
impl Analyzer {
    fn new(sample_rate: f32) -> Self {
        let mut cos = [[0.0; WINDOW]; 5];
        let mut sin = [[0.0; WINDOW]; 5];
        let mut wsum = 0.0;
        let nyquist = sample_rate * 0.5;
        for n in 0..WINDOW {
            let w = 0.5 - 0.5 * (2.0 * std::f32::consts::PI * n as f32 / (WINDOW - 1) as f32).cos();
            wsum += w;
            for (b, freq) in BANDS.iter().enumerate() {
                if *freq >= nyquist {
                    continue;
                }
                let phase = 2.0 * std::f32::consts::PI * freq * n as f32 / sample_rate;
                cos[b][n] = w * phase.cos();
                sin[b][n] = w * phase.sin();
            }
        }
        Self {
            ring: [0.0; WINDOW],
            pos: 0,
            cos,
            sin,
            // A full-scale sine at a band frequency comes out near 1.0.
            norm: 2.0 / wsum.max(1.0),
            levels: [0.0; 5],
            peak: 0.0,
            fresh: false,
        }
    }

    fn push(&mut self, sample: f32) {
        let sample = if sample.is_finite() { sample } else { 0.0 };
        self.ring[self.pos] = sample;
        self.pos = (self.pos + 1) % WINDOW;
        self.peak = self.peak.max(sample.abs());
        self.fresh = true;
    }

    fn payload(&mut self) -> LevelsPayload {
        let signal_present = self.fresh && self.peak > 1e-4;
        for (b, tilt) in TILT_DB.iter().enumerate() {
            let target = if signal_present {
                let (mut re, mut im) = (0.0f32, 0.0f32);
                for n in 0..WINDOW {
                    let x = self.ring[(self.pos + n) % WINDOW];
                    re += x * self.cos[b][n];
                    im += x * self.sin[b][n];
                }
                let mag = (re * re + im * im).sqrt() * self.norm;
                let db = 20.0 * (mag + 1e-9).log10() + tilt;
                ((db - FLOOR_DB) / -FLOOR_DB).clamp(0.0, 1.0)
            } else {
                0.0
            };
            let current = self.levels[b];
            let rate = if target > current { 0.6 } else { 0.25 };
            let next = current + (target - current) * rate;
            self.levels[b] = if next < 1e-3 { 0.0 } else { next };
        }
        self.peak = 0.0;
        self.fresh = false;
        LevelsPayload {
            levels: self.levels,
            signal_present,
        }
    }
}

#[cfg(windows)]
mod imp {
    use super::{icon_for, Analyzer};
    use crate::models::{AudioDevice, AudioState, LevelsPayload};
    use std::cell::Cell;
    use std::ffi::c_void;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;
    use std::time::{Duration, Instant};
    use windows::core::{IUnknown, Interface, Result, GUID, HRESULT, PCWSTR};
    use windows::Win32::Devices::FunctionDiscovery::PKEY_Device_FriendlyName;
    use windows::Win32::Foundation::BOOL;
    use windows::Win32::Media::Audio::Endpoints::IAudioEndpointVolume;
    use windows::Win32::Media::Audio::{
        eCommunications, eConsole, eMultimedia, eRender, ERole, IAudioCaptureClient, IAudioClient,
        IMMDevice, IMMDeviceEnumerator, MMDeviceEnumerator, PKEY_AudioEndpoint_FormFactor,
        AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK,
        DEVICE_STATE_ACTIVE, WAVEFORMATEX, WAVEFORMATEXTENSIBLE,
    };
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoTaskMemFree, CLSCTX_ALL, COINIT_MULTITHREADED,
        STGM_READ,
    };

    const CLSID_CPOLICY_CONFIG_CLIENT: GUID =
        GUID::from_u128(0x870af99c_171d_4f9e_af0d_e63df40c2bc9);
    const IID_IPOLICY_CONFIG: GUID = GUID::from_u128(0xf8679f50_850a_41cf_9c72_430f290290c8);
    // IUnknown (0..=2), then GetMixFormat 3, GetDeviceFormat 4, ResetDeviceFormat 5,
    // SetDeviceFormat 6, GetProcessingPeriod 7, SetProcessingPeriod 8, GetShareMode 9,
    // SetShareMode 10, GetPropertyValue 11, SetPropertyValue 12, SetDefaultEndpoint 13,
    // SetEndpointVisibility 14.
    const SLOT_SET_DEFAULT_ENDPOINT: usize = 13;
    type SetDefaultEndpointFn =
        unsafe extern "system" fn(this: *mut c_void, device_id: PCWSTR, role: ERole) -> HRESULT;

    const WAVE_FORMAT_PCM: u16 = 1;
    const WAVE_FORMAT_IEEE_FLOAT: u16 = 3;
    const WAVE_FORMAT_EXTENSIBLE: u16 = 0xFFFE;
    const SUBTYPE_PCM: GUID = GUID::from_u128(0x00000001_0000_0010_8000_00aa00389b71);
    const SUBTYPE_IEEE_FLOAT: GUID = GUID::from_u128(0x00000003_0000_0010_8000_00aa00389b71);

    thread_local! {
        static COM_READY: Cell<bool> = const { Cell::new(false) };
    }

    fn com_init() {
        COM_READY.with(|ready| {
            if !ready.get() {
                // RPC_E_CHANGED_MODE means the thread is already an STA, which
                // works fine for these APIs.
                unsafe {
                    let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
                }
                ready.set(true);
            }
        });
    }

    fn enumerator() -> Result<IMMDeviceEnumerator> {
        com_init();
        unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL) }
    }

    fn device_id(device: &IMMDevice) -> Option<String> {
        unsafe {
            let raw = device.GetId().ok()?;
            let id = raw.to_string().ok();
            CoTaskMemFree(Some(raw.0 as *const c_void));
            id
        }
    }

    fn describe(device: &IMMDevice, default_id: Option<&str>) -> Option<AudioDevice> {
        let id = device_id(device)?;
        let (name, form_factor) = unsafe {
            match device.OpenPropertyStore(STGM_READ) {
                Ok(store) => {
                    let name = store
                        .GetValue(&PKEY_Device_FriendlyName)
                        .map(|v| v.to_string())
                        .unwrap_or_default();
                    let form_factor = store
                        .GetValue(&PKEY_AudioEndpoint_FormFactor)
                        .ok()
                        .and_then(|v| u32::try_from(&v).ok())
                        .unwrap_or(u32::MAX);
                    (name, form_factor)
                }
                Err(_) => (String::new(), u32::MAX),
            }
        };
        let name = if name.is_empty() {
            "Unknown device".to_string()
        } else {
            name
        };
        Some(AudioDevice {
            icon: icon_for(&name, form_factor).to_string(),
            is_default: default_id == Some(id.as_str()),
            id,
            name,
        })
    }

    fn endpoint_volume() -> Result<IAudioEndpointVolume> {
        let device = unsafe { enumerator()?.GetDefaultAudioEndpoint(eRender, eConsole)? };
        unsafe { device.Activate(CLSCTX_ALL, None) }
    }

    pub fn get_audio_state() -> AudioState {
        let mut state = AudioState::default();
        let Ok(enumr) = enumerator() else {
            return state;
        };
        let default = unsafe { enumr.GetDefaultAudioEndpoint(eRender, eConsole).ok() };
        let default_id = default.as_ref().and_then(device_id);
        if let Ok(collection) = unsafe { enumr.EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE) } {
            let count = unsafe { collection.GetCount().unwrap_or(0) };
            for i in 0..count {
                if let Ok(device) = unsafe { collection.Item(i) } {
                    if let Some(info) = describe(&device, default_id.as_deref()) {
                        state.devices.push(info);
                    }
                }
            }
        }
        if let Some(device) = default {
            if let Ok(volume) = unsafe { device.Activate::<IAudioEndpointVolume>(CLSCTX_ALL, None) }
            {
                unsafe {
                    if let Ok(level) = volume.GetMasterVolumeLevelScalar() {
                        state.volume = level;
                    }
                    if let Ok(muted) = volume.GetMute() {
                        state.muted = muted.as_bool();
                    }
                }
            }
        }
        state
    }

    pub fn set_master_volume(volume: f32) -> Result<()> {
        let endpoint = endpoint_volume()?;
        unsafe {
            endpoint.SetMasterVolumeLevelScalar(volume, std::ptr::null())?;
            if volume > 0.01 {
                endpoint.SetMute(BOOL::from(false), std::ptr::null())?;
            }
        }
        Ok(())
    }

    pub fn select_audio_device(device_id: &str) -> Result<()> {
        com_init();
        let wide: Vec<u16> = device_id.encode_utf16().chain(Some(0)).collect();
        unsafe {
            let unknown: IUnknown =
                CoCreateInstance(&CLSID_CPOLICY_CONFIG_CLIENT, None, CLSCTX_ALL)?;
            let mut raw: *mut c_void = std::ptr::null_mut();
            unknown.query(&IID_IPOLICY_CONFIG, &mut raw).ok()?;
            if raw.is_null() {
                return Err(windows::Win32::Foundation::E_NOINTERFACE.into());
            }
            // Owns the IPolicyConfig reference; Release runs on drop.
            let policy = IUnknown::from_raw(raw);
            let vtable = *(policy.as_raw() as *const *const usize);
            let set_default: SetDefaultEndpointFn =
                std::mem::transmute(*vtable.add(SLOT_SET_DEFAULT_ENDPOINT));
            for role in [eConsole, eMultimedia, eCommunications] {
                set_default(policy.as_raw(), PCWSTR(wide.as_ptr()), role).ok()?;
            }
        }
        Ok(())
    }

    #[derive(Clone, Copy)]
    enum Sample {
        F32,
        I16,
        I24,
        I32,
    }

    struct Format {
        sample: Sample,
        channels: usize,
        block_align: usize,
        bytes_per_sample: usize,
        sample_rate: f32,
    }

    unsafe fn read_format(ptr: *const WAVEFORMATEX) -> Option<Format> {
        let fmt = std::ptr::read_unaligned(ptr);
        let tag = fmt.wFormatTag;
        let bits = fmt.wBitsPerSample;
        let is_float = match tag {
            WAVE_FORMAT_IEEE_FLOAT => true,
            WAVE_FORMAT_PCM => false,
            WAVE_FORMAT_EXTENSIBLE if fmt.cbSize >= 22 => {
                let ext = std::ptr::read_unaligned(ptr as *const WAVEFORMATEXTENSIBLE);
                let sub = ext.SubFormat;
                if sub == SUBTYPE_IEEE_FLOAT {
                    true
                } else if sub == SUBTYPE_PCM {
                    false
                } else {
                    return None;
                }
            }
            _ => return None,
        };
        let sample = match (is_float, bits) {
            (true, 32) => Sample::F32,
            (false, 16) => Sample::I16,
            (false, 24) => Sample::I24,
            (false, 32) => Sample::I32,
            _ => return None,
        };
        let channels = fmt.nChannels as usize;
        let block_align = fmt.nBlockAlign as usize;
        let bytes_per_sample = bits as usize / 8;
        if channels == 0 || block_align < channels * bytes_per_sample || fmt.nSamplesPerSec == 0 {
            return None;
        }
        Some(Format {
            sample,
            channels,
            block_align,
            bytes_per_sample,
            sample_rate: fmt.nSamplesPerSec as f32,
        })
    }

    unsafe fn read_sample(p: *const u8, sample: Sample) -> f32 {
        match sample {
            Sample::F32 => std::ptr::read_unaligned(p as *const f32),
            Sample::I16 => std::ptr::read_unaligned(p as *const i16) as f32 / 32768.0,
            Sample::I24 => {
                let b = std::ptr::read_unaligned(p as *const [u8; 3]);
                let v = i32::from_le_bytes([0, b[0], b[1], b[2]]) >> 8;
                v as f32 / 8_388_608.0
            }
            Sample::I32 => std::ptr::read_unaligned(p as *const i32) as f32 / 2_147_483_648.0,
        }
    }

    fn silent() -> LevelsPayload {
        LevelsPayload {
            levels: [0.0; 5],
            signal_present: false,
        }
    }

    pub fn levels_loop<F>(active: Arc<AtomicBool>, on_levels: F)
    where
        F: Fn(LevelsPayload) + Send + Sync + 'static,
    {
        com_init();
        loop {
            if !active.load(Ordering::Relaxed) {
                std::thread::sleep(Duration::from_millis(200));
                continue;
            }
            // Returns Ok when deactivated or the default device changed, Err when
            // the device went away or could not be opened; either way reopen.
            if capture(&active, &on_levels).is_err() {
                on_levels(silent());
                std::thread::sleep(Duration::from_millis(1000));
            }
        }
    }

    fn capture<F>(active: &AtomicBool, on_levels: &F) -> Result<()>
    where
        F: Fn(LevelsPayload),
    {
        let enumr = enumerator()?;
        let device = unsafe { enumr.GetDefaultAudioEndpoint(eRender, eConsole)? };
        let opened_id = device_id(&device);
        let client: IAudioClient = unsafe { device.Activate(CLSCTX_ALL, None)? };

        let format = unsafe {
            let mix = client.GetMixFormat()?;
            let format = read_format(mix);
            let init = match format {
                Some(_) => client.Initialize(
                    AUDCLNT_SHAREMODE_SHARED,
                    AUDCLNT_STREAMFLAGS_LOOPBACK,
                    2_000_000, // 200ms buffer, in 100ns units
                    0,
                    mix,
                    None,
                ),
                None => Err(windows::Win32::Foundation::E_NOTIMPL.into()),
            };
            CoTaskMemFree(Some(mix as *const c_void));
            init?;
            format
                .ok_or_else(|| windows::core::Error::from(windows::Win32::Foundation::E_NOTIMPL))?
        };

        let capture: IAudioCaptureClient = unsafe { client.GetService()? };
        unsafe { client.Start()? };

        let mut analyzer = Analyzer::new(format.sample_rate);
        let mut last_emit = Instant::now();
        let mut last_device_check = Instant::now();
        let result = loop {
            if !active.load(Ordering::Relaxed) {
                break Ok(());
            }
            std::thread::sleep(Duration::from_millis(10));

            if let Err(e) = drain(&capture, &format, &mut analyzer) {
                break Err(e);
            }

            if last_emit.elapsed() >= Duration::from_millis(50) {
                last_emit = Instant::now();
                on_levels(analyzer.payload());
            }

            // Loopback keeps following the old endpoint after the default
            // changes, so poll and reopen on the new one.
            if last_device_check.elapsed() >= Duration::from_secs(1) {
                last_device_check = Instant::now();
                let current = unsafe { enumr.GetDefaultAudioEndpoint(eRender, eConsole) }
                    .ok()
                    .and_then(|d| device_id(&d));
                if current != opened_id {
                    break Ok(());
                }
            }
        };
        unsafe {
            let _ = client.Stop();
        }
        result
    }

    fn drain(
        capture: &IAudioCaptureClient,
        format: &Format,
        analyzer: &mut Analyzer,
    ) -> Result<()> {
        unsafe {
            loop {
                // AUDCLNT_E_DEVICE_INVALIDATED surfaces here and bubbles up.
                if capture.GetNextPacketSize()? == 0 {
                    return Ok(());
                }
                let mut data: *mut u8 = std::ptr::null_mut();
                let mut frames: u32 = 0;
                let mut flags: u32 = 0;
                capture.GetBuffer(&mut data, &mut frames, &mut flags, None, None)?;
                let is_silent = flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0;
                for f in 0..frames as usize {
                    if is_silent || data.is_null() {
                        analyzer.push(0.0);
                        continue;
                    }
                    let frame = data.add(f * format.block_align);
                    let mut sum = 0.0;
                    for c in 0..format.channels {
                        sum += read_sample(frame.add(c * format.bytes_per_sample), format.sample);
                    }
                    analyzer.push(sum / format.channels as f32);
                }
                capture.ReleaseBuffer(frames)?;
            }
        }
    }
}
