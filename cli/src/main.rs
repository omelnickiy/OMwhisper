//! tinyasr: расшифровка аудио/видео файла в текст локально, моделями Telegram (github.com/dkaraush/tinyasr).
//! Звук декодирует ffmpeg (любой формат: ogg/opus из Telegram, m4a, mp3, wav, mp4...).

use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Instant;

/// Модели по умолчанию: `<корень>/bin/tinyasr` → `<корень>/models` (ссылки на бинарник раскрываются).
/// OMwhisper.app передаёт свою папку явно через `--models`.
fn default_models() -> PathBuf {
    std::env::current_exe()
        .and_then(|p| p.canonicalize())
        .ok()
        .and_then(|p| p.parent()?.parent().map(|root| root.join("models")))
        .unwrap_or_else(|| PathBuf::from("models"))
}

/// Тишина перед записью: без неё первое слово теряется, если речь начинается с первой миллисекунды.
const PAD_S: f32 = 0.5;

const USAGE: &str = "\
tinyasr — локальная расшифровка речи (модели Telegram tinyasr)

Использование:
  tinyasr [опции] <файл> [<файл> ...]
  «-» вместо файла: сырой звук из stdin (f32le, моно, 16 кГц)

Опции:
  -l, --lang <код>     язык: ru (по умолчанию), en, uk; auto — модель выбирает сама (медленнее в 3 раза)
  -m, --model <имя>    модель в папке моделей (по умолчанию en-ru-uk)
  -t, --timestamps     время начала у каждого куска: [мм:сс] текст
      --srt            субтитры SRT вместо текста
      --no-para        не разбивать текст на абзацы
      --greedy         быстрее, чуть менее точно (beam 1 вместо 4)
  -j, --threads <n>    потоков (по умолчанию 4)
  -v, --verbose        длительность, время и скорость в stderr
      --models <папка> где лежат модели (или переменная TINYASR_MODELS)
  -h, --help           эта справка
";

struct Args {
    files: Vec<PathBuf>,
    lang: String,
    model: String,
    timestamps: bool,
    srt: bool,
    para: bool,
    beam: usize,
    threads: usize,
    verbose: bool,
    models: PathBuf,
}

fn fail(msg: impl AsRef<str>) -> ! {
    eprintln!("tinyasr: {}", msg.as_ref());
    std::process::exit(1)
}

fn parse_args() -> Args {
    let mut a = Args {
        files: vec![],
        lang: "ru".into(),
        model: "en-ru-uk".into(),
        timestamps: false,
        srt: false,
        para: true,
        beam: tinyasr::DEFAULT_BEAM,
        threads: 4,
        verbose: false,
        models: std::env::var_os("TINYASR_MODELS").map(PathBuf::from).unwrap_or_else(default_models),
    };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        let mut value = |name: &str| it.next().unwrap_or_else(|| fail(format!("после {name} нужно значение")));
        match arg.as_str() {
            "-h" | "--help" => {
                print!("{USAGE}");
                std::process::exit(0)
            }
            "-l" | "--lang" => a.lang = value(&arg),
            "-m" | "--model" => a.model = value(&arg),
            "-t" | "--timestamps" => a.timestamps = true,
            "--srt" => a.srt = true,
            "--no-para" => a.para = false,
            "--greedy" => a.beam = 1,
            "-j" | "--threads" => a.threads = value(&arg).parse().unwrap_or_else(|_| fail("--threads: нужно число")),
            "-v" | "--verbose" => a.verbose = true,
            "--models" => a.models = value(&arg).into(),
            s if s.starts_with('-') && s.len() > 1 => fail(format!("неизвестная опция {s}\n\n{USAGE}")),
            _ => a.files.push(arg.into()),
        }
    }
    if a.files.is_empty() {
        eprint!("{USAGE}");
        std::process::exit(2)
    }
    a
}

fn read_model(dir: &Path, name: &str) -> Vec<u8> {
    let p = dir.join(name);
    std::fs::read(&p).unwrap_or_else(|e| fail(format!("не читается модель {}: {e}", p.display())))
}

/// Сырой f32le поток → сэмплы, с PAD_S тишины в начале. Читаем кусками, чтобы не держать ещё и сырые байты.
fn read_f32(mut r: impl Read, what: &str) -> Vec<f32> {
    let mut samples = vec![0.0f32; (PAD_S * tinyasr::SAMPLE_RATE as f32) as usize];
    let mut buf = vec![0u8; 1 << 16];
    let mut tail = 0usize;
    loop {
        let n = r.read(&mut buf[tail..]).unwrap_or_else(|e| fail(format!("{what}: {e}")));
        if n == 0 {
            break;
        }
        let have = tail + n;
        let whole = have / 4 * 4;
        samples.extend(buf[..whole].chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])));
        buf.copy_within(whole..have, 0);
        tail = have - whole;
    }
    samples
}

/// Любой аудио/видео файл → моно f32 16 кГц через ffmpeg, с PAD_S тишины в начале.
/// «-» — сырой звук из stdin: f32le, моно, 16 кГц (так его отдаёт приложение диктовки).
fn decode(path: &Path) -> Vec<f32> {
    if path.as_os_str() == "-" {
        return read_f32(std::io::stdin().lock(), "stdin");
    }
    if !path.exists() {
        fail(format!("нет файла {}", path.display()));
    }
    let mut child = Command::new("ffmpeg")
        .args(["-nostdin", "-hide_banner", "-loglevel", "error", "-i"])
        .arg(path)
        .args(["-vn", "-ac", "1", "-ar", "16000", "-f", "f32le", "-"])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap_or_else(|e| fail(format!("не запускается ffmpeg ({e}); поставь: brew install ffmpeg")));
    let samples = read_f32(child.stdout.take().unwrap(), "ffmpeg");
    let mut err = String::new();
    let _ = child.stderr.take().unwrap().read_to_string(&mut err);
    let status = child.wait().unwrap_or_else(|e| fail(format!("ffmpeg: {e}")));
    if !status.success() {
        fail(format!("ffmpeg не смог прочитать {}: {}", path.display(), err.trim()));
    }
    samples
}

/// Слова куска → строка: пробел перед словом, если оно не «приклеено» (join), абзацы tinypar сохраняются.
fn join_words(words: &[tinyasr::Word]) -> String {
    let mut s = String::new();
    for w in words {
        let glue = w.join || s.is_empty() || s.ends_with('\n') || w.text.starts_with('\n');
        if !glue {
            s.push(' ');
        }
        s.push_str(&w.text);
    }
    s
}

fn mmss(t: f32) -> String {
    let t = t.max(0.0) as u64;
    if t >= 3600 { format!("{}:{:02}:{:02}", t / 3600, t / 60 % 60, t % 60) } else { format!("{:02}:{:02}", t / 60, t % 60) }
}

fn srt_time(t: f32) -> String {
    let ms = (t.max(0.0) * 1000.0).round() as u64;
    format!("{:02}:{:02}:{:02},{:03}", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
}

fn main() {
    let a = parse_args();
    let t0 = Instant::now();
    let asr = read_model(&a.models, &format!("{}.tzf", a.model));
    let vad = read_model(&a.models, "silero_vad.onnx");
    let mut models = tinyasr::Models::load(tinyasr::Files { asr: &asr, vad: &vad }).unwrap_or_else(|e| fail(format!("модель не загрузилась: {e}")));
    drop(asr);
    drop(vad);
    models.set_threads(a.threads.max(1));
    // абзацы нужны только для сплошного текста
    if a.para && !a.timestamps && !a.srt {
        let para = read_model(&a.models, "tinypar.tpar");
        models.set_para(Some(&para)).unwrap_or_else(|e| fail(format!("tinypar не загрузился: {e}")));
    }
    let langs: Vec<&str> = if a.lang == "auto" { vec![] } else { vec![a.lang.as_str()] };
    if !langs.is_empty() && !models.langs().iter().any(|l| l.eq_ignore_ascii_case(&a.lang)) {
        fail(format!("в модели {} нет языка «{}», есть: {}", a.model, a.lang, models.langs().join(", ")));
    }
    let load_s = t0.elapsed().as_secs_f32();

    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    let many = a.files.len() > 1;
    for (i, path) in a.files.iter().enumerate() {
        let t1 = Instant::now();
        let audio = decode(path); // уже с PAD_S тишины в начале
        let dec_s = t1.elapsed().as_secs_f32();
        if many {
            if i > 0 {
                let _ = writeln!(out);
            }
            let _ = writeln!(out, "=== {} ===", path.display());
        }
        let t2 = Instant::now();
        let tr = tinyasr::Transcription::new(&models, &audio, &langs, a.beam);
        drop(audio); // Transcription держит свою копию
        let duration = (tr.duration() - PAD_S).max(0.0);
        let mut text = String::new();
        let mut n = 0;
        for words in tr {
            if words.is_empty() {
                continue;
            }
            let piece = join_words(&words);
            if a.srt || a.timestamps {
                let line = piece.split_whitespace().collect::<Vec<_>>().join(" ");
                if line.is_empty() {
                    continue;
                }
                if a.srt {
                    n += 1;
                    let (s, e) = (words.first().unwrap().start - PAD_S, words.last().unwrap().end - PAD_S);
                    let _ = writeln!(out, "{n}\n{} --> {}\n{line}\n", srt_time(s), srt_time(e));
                } else {
                    let _ = writeln!(out, "[{}] {line}", mmss(words.first().unwrap().start - PAD_S));
                }
            } else {
                // tinypar отдаёт переносы абзацев отдельными «словами» "\n" / "\n\n"
                if !piece.is_empty() && !text.is_empty() && !text.ends_with('\n') && !piece.starts_with('\n') {
                    text.push(' ');
                }
                text.push_str(&piece);
            }
            let _ = out.flush();
        }
        if !a.srt && !a.timestamps {
            let _ = writeln!(out, "{}", text.trim());
        }
        let asr_s = t2.elapsed().as_secs_f32();
        if a.verbose {
            eprintln!(
                "tinyasr: {} — аудио {:.1} с; модель {:.2} с, ffmpeg {:.2} с, распознавание {:.2} с (в {:.0} раз быстрее реального времени)",
                path.display(),
                duration,
                if i == 0 { load_s } else { 0.0 },
                dec_s,
                asr_s,
                if asr_s > 0.0 { duration / asr_s } else { 0.0 }
            );
        }
    }
}
