# create-translated-lyrics

This tool takes a YouTube URL, extracts the audio, transcribes the vocal content, translates the subtitles into another language, and renders an MP4 with the original audio and burned-in translated captions.

## Requirements
- `yt-dlp` (installed via Homebrew or pip)
- `ffmpeg` (with `ffprobe`)
- Ruby 3+ (standard library only)
- `OPENAI_API_KEY` environment variable
- Access to YouTube cookies when the video triggers "Sign in to confirm you're not a bot"

## Setup
1. Install dependencies (macOS/Homebrew example):
   ```bash
   brew install yt-dlp ffmpeg
   ```
2. Ensure `OPENAI_API_KEY` is exported:
   ```bash
   export OPENAI_API_KEY="sk-..."
   ```
3. (Optional) Provide YouTube cookies when needed:
   ```bash
   export YTDLP_COOKIES_FROM_BROWSER=firefox
   ```
   or
   ```bash
   export YTDLP_COOKIES=/path/to/youtube-cookies.txt
   ```
   `yt-dlp` can now read your signed-in session.

## Usage
```bash
cd create-translated-lyrics
./translate_lyrics.rb <youtube-url> <source-lang> <dest-lang>
```
- `<source-lang>` and `<dest-lang>` use ISO language codes (e.g. `en`, `es`).
- Outputs, including the downloaded MP3, translated `.srt`, and final `.mp4`, go into `translated-lyrics-output/<timestamp>/`.
  - By default the script pauses after transcription and waits for you to edit `*.en.srt`; saving that file and pressing Enter lets translation continue with your corrections.
  - To skip transcription and use your own cleaned-up SRT, run `./translate_lyrics.rb --source-srt /path/to/en.srt ...`.
  - Append `--auto-continue` to skip the pause if you trust the generated transcript.

## Notes
- The script writes a black 1280×720 video with the original audio and OpenAI-translated subtitles as burned-in captions.
- Translation is provided through the OpenAI `gpt-4o-mini` chat completion model.
- If `yt-dlp` hits rate limits (HTTP 429) or login gates, rerun after some delay or provide cookies.
- The script exits immediately when required tools (`yt-dlp`, `ffmpeg`, `ffprobe`) or `OPENAI_API_KEY` are missing.
