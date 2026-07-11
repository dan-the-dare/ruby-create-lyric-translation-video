#!/usr/bin/env ruby
require 'fileutils'
require 'json'
require 'net/http'
require 'optparse'
require 'securerandom'
require 'uri'
require 'shellwords'

FONT_PATTERNS = [
  'HelveticaNeue-CondensedBoldOblique',
  'HelveticaNeue-BoldItalic',
  'Arial:style=Bold Italic',
  'DejaVu Sans:style=Bold Oblique',
  'DejaVu Sans:style=Bold Italic'
].freeze

FONT_SIZE = (36 * 1.2).round
NEON_COLORS = %w[#39FF14 #FF6EC7 #ABF200 #17BEBB #F71735 #DFFF00 #7DF9FF #FFFA3C #E4007C #00FFFD].freeze
CREDIT_LOOKBACK_SECONDS = 8.0

def detect_font
  FONT_PATTERNS.each do |pattern|
    path = `fc-match -f '%{file}\\n' #{Shellwords.escape(pattern)}`
    return path.strip unless path.nil? || path.strip.empty?
  rescue Errno::ENOENT
    break
  end

  'DejaVu-Sans'
end

FONT_PATH = detect_font

def neon_background_color
  @neon_background_color ||= NEON_COLORS.sample
end

def accent_background_color
  @accent_background_color ||= begin
    digits = neon_background_color.delete_prefix('#').scan(/../).map { |part| part.hex }
    lighter = digits.map do |value|
      ((value + 255) * 0.5).round.clamp(0, 255)
    end
    '#%02X%02X%02X' % lighter
  end
end

options = {}
OptionParser.new do |opts|
  opts.on('--ai-background DESCRIPTION', 'Generate a short AI background video from DESCRIPTION') do |desc|
    options[:ai_background] = desc
  end
  opts.on('--source-srt PATH', 'Use an existing English SRT file instead of running transcription') do |path|
    options[:source_srt] = path
  end
  opts.on('--auto-continue', 'Skip the pause after transcription and continue immediately') do
    options[:auto_continue] = true
  end
end.parse!

def abort_with(message)
  warn message
  exit 1
end

def ensure_tool!(name)
  return if system("command -v #{name} >/dev/null 2>&1")
  abort_with("`#{name}` is required but not installed or not on PATH")
end

def run!(*args)
  puts "→ #{args.join(' ')}"
  success = system(*args)
  abort_with("Command failed: #{args.join(' ')}") unless success
end

def capture_output!(*args)
  puts "→ #{args.join(' ')}"
  output = `#{args.map { |arg| Shellwords.escape(arg) }.join(' ')}`
  abort_with("Command failed: #{args.join(' ')}") unless $?.success?
  output
end

OPENAI_API_KEY = ENV['OPENAI_API_KEY']

def translate_block(text, source, dest)
  return '' if text.nil? || text.strip.empty?

  openai_translate(text, source, dest)
end

def yt_dlp_cookie_options
  opts = []
  cookie_path = ENV['YTDLP_COOKIES']
  opts.concat(['--cookies', cookie_path]) if cookie_path && !cookie_path.strip.empty?
  browser = ENV['YTDLP_COOKIES_FROM_BROWSER']
  opts.concat(['--cookies-from-browser', browser.strip]) if browser && !browser.strip.empty?
  opts
end

def openai_transcription_request_messages(prompt)
  [
    {
      role: 'user',
      content: prompt
    }
  ]
end

# Guidance that tells Whisper to keep both speech and lyrics.
TRANSCRIPTION_PROMPT_INSTRUCTIONS = <<~PROMPT
  Transcribe every vocal sound in the audio, including both spoken dialogue and singing, in the order it appears.
  Keep the lyrics and speech intact, even if they overlap, and output a complete SRT that captures every line.
PROMPT

def openai_chat_completion(messages, temperature = 0.2)
  abort_with('OPENAI_API_KEY is not set') unless OPENAI_API_KEY && !OPENAI_API_KEY.strip.empty?

  uri = URI('https://api.openai.com/v1/chat/completions')
  request = Net::HTTP::Post.new(uri)
  request['Content-Type'] = 'application/json'
  request['Authorization'] = "Bearer #{OPENAI_API_KEY}"

  request.body = {
    model: 'gpt-4o-mini',
    messages: messages,
    temperature: temperature
  }.to_json

  response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) do |http|
    http.request(request)
  end

  unless response.is_a?(Net::HTTPSuccess)
    abort_with("OpenAI request failed with HTTP #{response.code}")
  end

  payload = JSON.parse(response.body)
  content = payload.dig('choices', 0, 'message', 'content')
  return content.strip unless content.nil? || content.strip.empty?

  abort_with('OpenAI response did not include content')
rescue JSON::ParserError
  abort_with('Unexpected response from OpenAI')
end

def openai_translate(text, source, dest)
  prompt = <<~PROMPT
    Translate the following text from #{source} to #{dest}. Preserve punctuation and line breaks. Respond with only the translated text, keeping the same line structure.

    #{text.strip}
  PROMPT

  openai_chat_completion(openai_transcription_request_messages(prompt), 0.2)
end

def openai_transcribe_audio(audio_path, language, output_path)
  abort_with('OPENAI_API_KEY is not set') unless OPENAI_API_KEY && !OPENAI_API_KEY.strip.empty?

  uri = URI('https://api.openai.com/v1/audio/transcriptions')
  boundary = "----RubyMultipart#{SecureRandom.hex(8)}"
  request = Net::HTTP::Post.new(uri)
  request['Content-Type'] = "multipart/form-data; boundary=#{boundary}"
  request['Authorization'] = "Bearer #{OPENAI_API_KEY}"

  body = ''.dup
  body.force_encoding('ASCII-8BIT')

  append = lambda do |chunk|
    body << chunk.to_s.b
  end

  append.call("--#{boundary}\r\n")
  append.call("Content-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n")
  append.call("--#{boundary}\r\n")
  append.call("Content-Disposition: form-data; name=\"response_format\"\r\n\r\nsrt\r\n")
  append.call("--#{boundary}\r\n")
  append.call("Content-Disposition: form-data; name=\"prompt\"\r\n\r\n#{TRANSCRIPTION_PROMPT_INSTRUCTIONS}\r\n")
  if language && !language.strip.empty?
    append.call("--#{boundary}\r\n")
    append.call("Content-Disposition: form-data; name=\"language\"\r\n\r\n#{language}\r\n")
  end
  append.call("--#{boundary}\r\n")
  append.call("Content-Disposition: form-data; name=\"file\"; filename=\"#{File.basename(audio_path)}\"\r\n")
  append.call("Content-Type: audio/mpeg\r\n\r\n")
  body << File.binread(audio_path)
  append.call("\r\n--#{boundary}--\r\n")

  request.body = body

  response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) do |http|
    http.request(request)
  end

  unless response.is_a?(Net::HTTPSuccess)
    abort_with("OpenAI transcription failed with HTTP #{response.code}")
  end

  srt_text = response.body.encode('UTF-8', 'ASCII-8BIT', invalid: :replace, undef: :replace, replace: '')
  File.write(output_path, srt_text, encoding: 'UTF-8')
  output_path
end

def ai_background_spec(description)
  prompt = <<~PROMPT
    Given the following background description, respond with a JSON object { "colors": ["#RRGGBB", "#RRGGBB"], "speed": 0.3 } describing two accent colors and an animation speed between 0.1 and 1.0. Do not wrap the JSON in markdown or prose.

    Description: "#{description}"
  PROMPT

  content = openai_chat_completion([{ role: 'user', content: prompt }], 0.3)
  json_text = content[/\{.*\}/m] || content
  JSON.parse(json_text)
rescue JSON::ParserError
  {
    'colors' => [neon_background_color, accent_background_color],
    'speed' => 0.3
  }
end

def hex_to_rgb(hex)
  hex = hex.delete_prefix('#')
  hex = hex[0, 6].ljust(6, '0')
  hex.scan(/../).map { |part| part.hex }
end

def text_color_for_background(hex)
  r, g, b = hex_to_rgb(hex)
  luminance = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0
  luminance > 0.6 ? 'black' : 'white'
end

def color_expr(value1, value2, sin_speed, offset = 400)
  "clip(#{value1} + (#{value2}-#{value1})*0.5*(1 + sin(#{sin_speed}*t + (X + Y)/#{offset})))"
end

def generate_ai_background(description, workdir, duration)
  spec = ai_background_spec(description)
  colors = spec['colors'] || []
  primary = colors[0] || neon_background_color
  secondary = colors[1] || accent_background_color
  speed = spec['speed'] || 0.3

  r1, g1, b1 = hex_to_rgb(primary)
  r2, g2, b2 = hex_to_rgb(secondary)
  sin_speed = format('%.6f', 2 * Math::PI * speed)
  filter = [
    'format=rgba',
    "geq=r='#{color_expr(r1, r2, sin_speed)}'",
    "g='#{color_expr(g1, g2, sin_speed)}'",
    "b='#{color_expr(b1, b2, sin_speed)}'"
  ].join(',')

  background_path = File.join(workdir, 'ai_background.mp4')
  run!(
    'ffmpeg',
    '-y',
    '-f', 'lavfi',
    '-i', "color=c=#{primary}:s=1280x720:d=#{duration}",
    '-vf', filter,
    '-c:v', 'libx264',
    '-pix_fmt', 'yuv420p',
    '-t', duration.to_s,
    background_path
  )

  background_path
end

def generate_color_background(duration, workdir)
  color = neon_background_color
  background_path = File.join(workdir, 'color_background.mp4')
  run!(
    'ffmpeg',
    '-y',
    '-f', 'lavfi',
    '-i', "color=c=#{color}:s=1280x720:d=#{duration}",
    '-c:v', 'libx264',
    '-pix_fmt', 'yuv420p',
    background_path
  )
  background_path
end

def parse_srt(path)
  File.read(path, encoding: 'UTF-8').strip.split(/\r?\n\r?\n+/).map do |chunk|
    lines = chunk.lines.map(&:chomp)
    next if lines.empty?

    {
      index: lines[0],
      time: lines[1],
      text: lines[2..]&.join("\n") || ''
    }
  end.compact
end

def iterative_transcript_review(path)
  loop do
    puts "Edit #{path}, listen again, then press Enter to check the results."
    STDIN.gets
    print 'Is the transcript now correct? (y/n) '
    STDOUT.flush
    answer = STDIN.gets&.strip&.downcase
    break if answer == 'y'
    puts 'Keep reviewing and fixing the transcript before continuing.'
  end
end

def safe_basename(path)
  File.basename(path, File.extname(path)).gsub(/[^0-9A-Za-z\-]/, '_')
end

def duration_seconds(path)
  output = `ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 #{Shellwords.escape(path)}`.strip
  return 0.0 if output.empty?
  output.to_f
end

def timecode_to_seconds(value)
  return nil unless value
  parts = value.strip.split(':')
  return nil unless parts.length == 3
  hours = parts[0].to_i
  minutes = parts[1].to_i
  seconds = parts[2].tr(',', '.').to_f
  hours * 3600 + minutes * 60 + seconds
rescue StandardError
  nil
end

def parse_time_range(line)
  start_str, end_str = line.split('-->').map(&:strip)
  [timecode_to_seconds(start_str), timecode_to_seconds(end_str)]
rescue StandardError
  [nil, nil]
end

def credit_message?(text)
  return false if text.nil? || text.strip.empty?

  prompt = <<~PROMPT
    Determine whether the following subtitle text is a credit line such as "Subtitles created by..." or "Subtítulos realizados por...". Reply with a single word: "yes" if it is a credit line, otherwise reply "no".

    #{text.strip}
  PROMPT

  response = openai_chat_completion(openai_transcription_request_messages(prompt), 0.0)
  response&.strip&.downcase&.start_with?('yes')
rescue StandardError
  false
end

def cleanup_credit_blocks!(blocks, total_duration)
  return if blocks.nil? || blocks.empty?

  cutoff = [total_duration - CREDIT_LOOKBACK_SECONDS, 0.0].max
  tail_blocks = blocks.select do |block|
    start_time, end_time = parse_time_range(block[:time])
    start_time && end_time && end_time >= cutoff
  end
  return if tail_blocks.empty?

  snippet = tail_blocks.map { |block| block[:text].to_s.strip }.reject(&:empty?).join("\n")
  return if snippet.empty?
  return unless credit_message?(snippet)

  blocks.reject! { |block| tail_blocks.include?(block) }
  puts "Removed #{tail_blocks.size} closing subtitle credit block(s)."
end

def build_segment_intervals(blocks, total_duration)
  segments = []
  current_time = 0.0

  blocks.each do |block|
    start_time, end_time = parse_time_range(block[:time])
    next unless start_time && end_time && end_time > start_time

    if start_time > current_time
      gap = start_time - current_time
      segments << { translation: '', english: '', duration: gap } if gap > 0.01
    end

    duration = end_time - start_time
    segments << {
      translation: block[:translated_text] || '',
      english: block[:original_text] || '',
      duration: duration
    } if duration > 0.01
    current_time = end_time
  end

  if total_duration - current_time > 0.01
    segments << {
      translation: '',
      english: '',
      duration: total_duration - current_time
    }
  end

  segments
end

def create_blank_image(workdir)
  path = File.join(workdir, 'blank.png')
  return path if File.exist?(path)

  run!(
    'convert',
    '-size', '1280x720',
    'xc:none',
    path
  )

  path
end

def create_text_image(translation, english, index, workdir)
  translation_text = translation.to_s.strip
  english_text = english.to_s.strip

  translation_image = nil
  translation_shadow = nil

  unless translation_text.empty?
    translation_file = File.join(workdir, "subtitle_translation_#{index}.txt")
    File.write(translation_file, translation_text)
    translation_image = File.join(workdir, "subtitle_text_#{index}.png")
    translation_shadow = File.join(workdir, "subtitle_shadow_#{index}.png")
    translation_fill = text_color_for_background(neon_background_color)

    run!(
      'convert',
      '-size', '1100x220',
      '-background', 'none',
      '-fill', translation_fill,
      '-font', FONT_PATH,
      '-pointsize', FONT_SIZE.to_s,
      '-gravity', 'center',
      "caption:@#{translation_file}",
      translation_image
    )

    run!(
      'convert',
      translation_image,
      '-alpha', 'set',
      '-background', 'none',
      '-shadow', '90x4+5+5',
      translation_shadow
    )
  end

  english_image = nil

  unless english_text.empty?
    english_file = File.join(workdir, "subtitle_english_#{index}.txt")
    File.write(english_file, english_text)
    english_image = File.join(workdir, "subtitle_english_#{index}.png")
    english_fill = text_color_for_background(accent_background_color)

    run!(
      'convert',
      '-size', '1100x120',
      '-background', accent_background_color,
      '-fill', english_fill,
      '-font', FONT_PATH,
      '-pointsize', (FONT_SIZE - 8).clamp(10, FONT_SIZE).to_s,
      '-gravity', 'center',
      "caption:@#{english_file}",
      english_image
    )
  end

  final_image = File.join(workdir, "subtitle_image_#{index}.png")
  convert_args = [
    'convert',
    '-size', '1280x720',
    '-background', neon_background_color,
    "xc:#{neon_background_color}"
  ]

  if translation_image && translation_shadow
    convert_args += [
      translation_shadow,
      '-gravity', 'center',
      '-composite',
      translation_image,
      '-gravity', 'center',
      '-composite'
    ]
  end

  if english_image
    convert_args += [
      english_image,
      '-gravity', 'south',
      '-geometry', '+0+60',
      '-composite'
    ]
  end

  convert_args << final_image
  run!(*convert_args)

  final_image
end

def build_text_video(blocks, total_duration, workdir)
  ensure_tool!('convert')

  segments = build_segment_intervals(blocks, total_duration)
  return nil if segments.empty?

  blank_image = create_blank_image(workdir)
  segment_videos = []

  segments.each_with_index do |segment, index|
    if segment[:translation].to_s.strip.empty? && segment[:english].to_s.strip.empty?
      image = blank_image
    else
      image = create_text_image(segment[:translation], segment[:english], index, workdir)
    end
    segment_video = File.join(workdir, format('segment_%03d.mp4', index))

    run!(
      'ffmpeg',
      '-y',
      '-loop', '1',
      '-i', image,
      '-t', format('%.3f', segment[:duration]),
      '-c:v', 'libx264',
      '-pix_fmt', 'yuv420p',
      '-vf', 'fps=25',
      '-an',
      segment_video
    )

    segment_videos << segment_video
  end

  list_file = File.join(workdir, 'segments.txt')
  File.open(list_file, 'w', encoding: 'UTF-8') do |file|
    segment_videos.each do |segment|
      file.puts("file '#{segment}'")
    end
  end

  text_track = File.join(workdir, 'text_track.mp4')
  run!(
    'ffmpeg',
    '-y',
    '-f', 'concat',
    '-safe', '0',
    '-i', list_file,
    '-c:v', 'libx264',
    '-pix_fmt', 'yuv420p',
    '-r', '25',
    '-movflags', '+faststart',
    text_track
  )

  text_track
end

url, src_lang, dest_lang = ARGV
abort_with('Usage: translate_lyrics.rb <youtube-url> <source-lang> <dest-lang>') unless url && src_lang && dest_lang

ensure_tool!('yt-dlp')
ensure_tool!('ffmpeg')
ensure_tool!('ffprobe')

timestamp = Time.now.strftime('%Y%m%d%H%M%S')
run_id = "#{timestamp}-#{SecureRandom.hex(4)}"
workdir = File.join(Dir.pwd, 'translated-lyrics-output', run_id)
FileUtils.mkdir_p(workdir)
puts "Working in #{workdir}"

audio_cmd = [
  'yt-dlp',
  *yt_dlp_cookie_options,
  '--extract-audio',
  '--audio-format', 'mp3',
  '--no-playlist',
  '--print', 'after_move:filepath',
  '--output', File.join(workdir, '%(title)s.%(ext)s'),
  url
]
audio_path = capture_output!(*audio_cmd).lines.map(&:strip).reject(&:empty?).last
abort_with('Could not locate downloaded audio') if audio_path.nil? || audio_path.empty?
abort_with("Downloaded audio does not exist: #{audio_path}") unless File.exist?(audio_path)

audio_duration = duration_seconds(audio_path)

safe_title = safe_basename(audio_path)
transcribed_srt = File.join(workdir, "#{safe_title}.#{src_lang}.srt")
source_srt = options[:source_srt]&.strip

if source_srt && !source_srt.empty?
  source_srt = File.expand_path(source_srt, Dir.pwd)
  abort_with("Provided source SRT does not exist: #{source_srt}") unless File.exist?(source_srt)
  puts "Using provided source subtitles: #{source_srt}"
else
  puts "Transcribing audio to #{transcribed_srt}…"
  openai_transcribe_audio(audio_path, src_lang, transcribed_srt)
  unless options[:auto_continue]
    iterative_transcript_review(transcribed_srt)
  end
  source_srt = transcribed_srt
end

blocks = parse_srt(source_srt)
cleanup_credit_blocks!(blocks, audio_duration)
blocks.each do |block|
  block[:original_text] = block[:text]
  translated_text = translate_block(block[:text], src_lang, dest_lang).to_s.upcase
  block[:translated_text] = translated_text
  block[:text] = translated_text
end

video_duration = [audio_duration, 1.0].max
video_path = File.join(workdir, "#{safe_title}.#{dest_lang}.mp4")

background_duration = 6.0
background_video =
  if options[:ai_background]&.strip&.empty? == false
    generate_ai_background(options[:ai_background], workdir, background_duration)
  else
    generate_color_background(background_duration, workdir)
  end

text_track = build_text_video(blocks, video_duration, workdir)
abort_with('Could not render subtitle video') unless text_track

merge_cmd = [
  'ffmpeg',
  '-y',
  '-stream_loop', '-1',
  '-i', background_video,
  '-i', text_track,
  '-i', audio_path,
  '-filter_complex', "[0:v][1:v]overlay=0:0:format=auto:shortest=1[v]",
  '-map', '[v]',
  '-map', '2:a',
  '-c:v', 'libx264',
  '-pix_fmt', 'yuv420p',
  '-c:a', 'aac',
  '-b:a', '192k',
  '-shortest',
  video_path
]
run!(*merge_cmd)

puts "Completed video: #{video_path}"
