# frozen_string_literal: true

require 'pg'
require 'bcrypt'

begin
  require 'dotenv'
  # 現在の作業ディレクトリ、またはアプリルート付近の .env を探して読み込む
  candidates = [
    File.expand_path('.env', Dir.pwd),
    File.expand_path('../.env', __dir__),
    File.expand_path('../../.env', __dir__)
  ]
  env_file = candidates.find { |path| File.exist?(path) }
  Dotenv.load(env_file) if env_file
rescue LoadError
  # dotenv が読み込めない場合でも環境変数 DATABASE_URL があれば動作可能
end

module AppDatabase
  module_function

  def database_url
    url = ENV['DATABASE_URL'].to_s.strip
    raise '環境変数 DATABASE_URL が設定されていません。.env に Neon の接続URLを設定してください。' if url.empty?

    url
  end

  def connection
    conn = PG.connect(database_url)
    setup_schema(conn)
    conn
  end

  def setup_schema(conn)
    conn.exec(<<~SQL)
      CREATE TABLE IF NOT EXISTS users (
        id SERIAL PRIMARY KEY,
        email TEXT NOT NULL UNIQUE,
        password_digest TEXT NOT NULL,
        name TEXT NOT NULL,
        country_of_origin TEXT DEFAULT '',
        native_language TEXT DEFAULT '',
        years_in_japan TEXT DEFAULT '',
        target_department TEXT DEFAULT '',
        created_at TEXT NOT NULL
      );
    SQL

    conn.exec(<<~SQL)
      CREATE TABLE IF NOT EXISTS evaluations (
        id SERIAL PRIMARY KEY,
        user_id INTEGER NOT NULL,
        mode TEXT NOT NULL,
        difficulty TEXT NOT NULL,
        score_text TEXT NOT NULL,
        advice_text TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
      );
    SQL
  end

  def normalize_row(row)
    return nil unless row

    normalized = row.transform_keys(&:to_s)
    normalized['id'] = normalized['id'].to_i if normalized.key?('id') && !normalized['id'].nil?
    normalized['user_id'] = normalized['user_id'].to_i if normalized.key?('user_id') && !normalized['user_id'].nil?
    normalized
  end

  def find_user_by_id(id)
    return nil if id.nil?

    conn = connection
    puts "[DB Debug] Neon PostgreSQL searching id=#{id.inspect} (to_i=#{id.to_i})"
    res = conn.exec_params(
      'SELECT id, email, name, country_of_origin, native_language, years_in_japan, target_department, created_at FROM users WHERE id = $1 LIMIT 1',
      [id.to_i]
    )
    row = res.ntuples.zero? ? nil : res[0]
    puts "[DB Debug] row=#{row.inspect}"
    normalize_row(row)
  rescue => e
    warn "[DB Debug] find_user_by_id error: #{e.class} - #{e.message}"
    nil
  ensure
    conn&.close
  end

  def find_user_by_email(email)
    return nil if email.nil? || email.strip.empty?

    conn = connection
    res = conn.exec_params(
      'SELECT * FROM users WHERE LOWER(email) = LOWER($1) LIMIT 1',
      [email.strip]
    )
    row = res.ntuples.zero? ? nil : res[0]
    normalize_row(row)
  ensure
    conn&.close
  end

  def create_user(email:, password:, name:)
    clean_email = email.to_s.strip.downcase
    clean_name = name.to_s.strip
    raise ArgumentError, 'メールアドレスを入力してください' if clean_email.empty?
    raise ArgumentError, '名前を入力してください' if clean_name.empty?
    raise ArgumentError, 'パスワードは6文字以上で入力してください' if password.to_s.length < 6
    raise ArgumentError, 'このメールアドレスはすでに登録されています' if find_user_by_email(clean_email)

    digest = BCrypt::Password.create(password)
    now = Time.now.strftime('%Y-%m-%d %H:%M:%S')

    conn = connection
    res = conn.exec_params(
      <<~SQL,
        INSERT INTO users (email, password_digest, name, created_at)
        VALUES ($1, $2, $3, $4)
        RETURNING id
      SQL
      [clean_email, digest, clean_name, now]
    )
    new_id = res[0]['id'].to_i
    find_user_by_id(new_id)
  ensure
    conn&.close
  end

  def authenticate_user(email:, password:)
    user = find_user_by_email(email)
    return nil unless user
    return nil unless BCrypt::Password.new(user['password_digest']) == password.to_s

    user
  end

  def update_profile(user_id:, name:, country_of_origin:, native_language:, years_in_japan:, target_department:)
    clean_name = name.to_s.strip
    raise ArgumentError, '名前は必須です' if clean_name.empty?

    conn = connection
    conn.exec_params(
      <<~SQL,
        UPDATE users
        SET name = $1,
            country_of_origin = $2,
            native_language = $3,
            years_in_japan = $4,
            target_department = $5
        WHERE id = $6
      SQL
      [
        clean_name,
        country_of_origin.to_s.strip,
        native_language.to_s.strip,
        years_in_japan.to_s.strip,
        target_department.to_s.strip,
        user_id.to_i
      ]
    )
    find_user_by_id(user_id)
  ensure
    conn&.close
  end

  def save_evaluation(user_id:, mode:, difficulty:, score_text:, advice_text:)
    return nil if user_id.nil?

    now = Time.now.strftime('%Y-%m-%d %H:%M:%S')
    conn = connection
    res = conn.exec_params(
      <<~SQL,
        INSERT INTO evaluations (user_id, mode, difficulty, score_text, advice_text, created_at)
        VALUES ($1, $2, $3, $4, $5, $6)
        RETURNING id
      SQL
      [
        user_id.to_i,
        mode.to_s,
        difficulty.to_s,
        score_text.to_s,
        advice_text.to_s,
        now
      ]
    )
    res[0]['id'].to_i
  ensure
    conn&.close
  end

  def list_evaluations(user_id)
    return [] if user_id.nil?

    conn = connection
    res = conn.exec_params(
      'SELECT id, mode, difficulty, score_text, advice_text, created_at FROM evaluations WHERE user_id = $1 ORDER BY id DESC',
      [user_id.to_i]
    )
    res.map { |r| normalize_row(r) }
  ensure
    conn&.close
  end
end
