document.addEventListener('DOMContentLoaded', () => {
  const startInterviewBtn = document.getElementById('start-interview-btn');
  const interviewControls = document.getElementById('interview-controls');
  const btnStartSpeech = document.getElementById('btn-start-speech');
  const btnStopSpeech = document.getElementById('btn-stop-speech');
  const btnSendAnswer = document.getElementById('btn-send-answer');
  const endCallBtn = document.getElementById('end-call-btn');
  const userInputText = document.getElementById('user-input-text');
  const interviewerText = document.getElementById('interviewer-text');
  const avatar = document.querySelector('.interviewer-avatar');
  const mouthImage = document.getElementById('interviewer-mouth');
  const coachPanel = document.getElementById('coach-panel');
  const coachText = document.getElementById('coach-text');
  const modeTitle = document.getElementById('mode-title');
  const difficultyBadge = document.getElementById('difficulty-badge');

  const config = window.INTERVIEW_CONFIG || { mode: 'practice', difficulty: 'normal' };
  const isPracticeMode = config.mode === 'practice';

  const MODE_LABELS = { practice: '練習モード', real: '本番モード' };
  if (modeTitle) modeTitle.textContent = MODE_LABELS[config.mode] || '面接';
  if (difficultyBadge) {
    difficultyBadge.textContent = `難易度：${String(config.difficulty).toUpperCase()}`;
  }

  let ws = null;
  let player = null;
  let currentResponseText = '';
  let isAITalking = false;
  let mouthTimer = null;
  const mouthFrames = [
    '/images/mouth_1.png',
    '/images/mouth_2.png',
    '/images/mouth_3.png',
    '/images/mouth_4.png',
    '/images/mouth_5.png',
    '/images/mouth_close.png'
  ];

  function setInterviewerMouthState(talking) {
    if (!mouthImage) return;
    if (talking) {
      avatar && avatar.classList.add('talking');
      if (!mouthTimer) {
        mouthTimer = setInterval(() => {
          const randomIndex = Math.floor(Math.random() * mouthFrames.length);
          mouthImage.src = mouthFrames[randomIndex];
        }, 120);
      }
    } else {
      avatar && avatar.classList.remove('talking');
      if (mouthTimer) {
        clearInterval(mouthTimer);
        mouthTimer = null;
      }
      mouthImage.src = '/images/mouth_close.png';
    }
  }

  function showCoachAdvice(advice) {
    if (!coachPanel || !coachText) return;
    coachText.textContent = advice;
    coachPanel.classList.remove('hidden');
  }

  function showEvaluation(result) {
    const modal = document.getElementById('eval-modal');
    if (!modal) return;

    const scoresEl = document.getElementById('eval-score');
    const adviceEl = document.getElementById('eval-advice');
    if (scoresEl) scoresEl.textContent = result.score_text || '評価はありません';
    if (adviceEl) adviceEl.textContent = result.advice_text || '';

    modal.classList.remove('hidden');
  }

  // 音声プレイヤー
  function buildAudioPlayer() {
    return {
      audioContext: null,
      sampleRate: 24000,
      nextStartTime: 0,
      activeNodes: [],
      isPlaying: false,
      leftoverByte: null,
      sampleBuffer: [],
      minSamplesToPlay: 1200,
      flushTimer: null,

      init() {
        if (!this.audioContext) {
          const AudioContextClass = window.AudioContext || window.webkitAudioContext;
          this.audioContext = new AudioContextClass({ latencyHint: 'interactive' });
        }
        if (this.audioContext.state === 'suspended') {
          this.audioContext.resume();
        }
      },

      enqueuePcmChunk(base64Data) {
        this.init();
        if (!base64Data) return;

        try {
          const binaryString = window.atob(base64Data);
          const incomingLen = binaryString.length;
          let bytes;

          if (this.leftoverByte !== null) {
            bytes = new Uint8Array(incomingLen + 1);
            bytes[0] = this.leftoverByte;
            this.leftoverByte = null;
            for (let i = 0; i < incomingLen; i++) {
              bytes[i + 1] = binaryString.charCodeAt(i);
            }
          } else {
            bytes = new Uint8Array(incomingLen);
            for (let i = 0; i < incomingLen; i++) {
              bytes[i] = binaryString.charCodeAt(i);
            }
          }

          if (bytes.length % 2 !== 0) {
            this.leftoverByte = bytes[bytes.length - 1];
            bytes = bytes.subarray(0, bytes.length - 1);
          }

          if (bytes.length === 0) return;

          const samplesCount = bytes.length / 2;
          const dataView = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
          for (let i = 0; i < samplesCount; i++) {
            const int16 = dataView.getInt16(i * 2, true);
            this.sampleBuffer.push(int16 / 32768.0);
          }

          if (this.sampleBuffer.length >= this.minSamplesToPlay) {
            this.flush();
          } else if (!this.flushTimer) {
            this.flushTimer = setTimeout(() => {
              this.flushTimer = null;
              this.flush();
            }, 25);
          }
        } catch (e) {
          console.error('[AudioPlayer] Error decoding/playing PCM audio:', e);
        }
      },

      flush() {
        if (this.flushTimer) {
          clearTimeout(this.flushTimer);
          this.flushTimer = null;
        }
        if (this.sampleBuffer.length === 0 || !this.audioContext) return;

        const samples = new Float32Array(this.sampleBuffer);
        this.sampleBuffer = [];

        const buffer = this.audioContext.createBuffer(1, samples.length, this.sampleRate);
        buffer.getChannelData(0).set(samples);

        const sourceNode = this.audioContext.createBufferSource();
        sourceNode.buffer = buffer;
        sourceNode.connect(this.audioContext.destination);

        const currentTime = this.audioContext.currentTime;
        if (!this.isPlaying || this.nextStartTime < currentTime) {
          this.nextStartTime = currentTime + 0.025;
        }

        sourceNode.start(this.nextStartTime);
        this.nextStartTime += buffer.duration;
        this.activeNodes.push(sourceNode);
        this.isPlaying = true;

        sourceNode.onended = () => {
          const index = this.activeNodes.indexOf(sourceNode);
          if (index > -1) {
            this.activeNodes.splice(index, 1);
          }
          if (this.activeNodes.length === 0 && this.sampleBuffer.length === 0) {
            this.isPlaying = false;
          }
        };
      },

      stop() {
        if (this.flushTimer) {
          clearTimeout(this.flushTimer);
          this.flushTimer = null;
        }
        this.sampleBuffer = [];
        this.leftoverByte = null;
        for (const node of this.activeNodes) {
          try {
            node.stop();
            node.disconnect();
          } catch (e) {}
        }
        this.activeNodes = [];
        if (this.audioContext) {
          this.nextStartTime = this.audioContext.currentTime;
        }
        this.isPlaying = false;
      }
    };
  }

  // WebSocket接続の開始
  function connectWebSocket() {
    player = buildAudioPlayer();

    const protocol = location.protocol === 'https:' ? 'wss:' : 'ws:';
    const wsUrl = `${protocol}//${location.host}/ws` +
      `?mode=${encodeURIComponent(config.mode)}` +
      `&difficulty=${encodeURIComponent(config.difficulty)}`;

    ws = new WebSocket(wsUrl);

    ws.onopen = () => {
      console.log('WebSocket接続確立：面接官が質問を準備します');
    };

    ws.onmessage = async (event) => {
      let messageData;
      try {
        if (event.data instanceof Blob) {
          messageData = JSON.parse(await event.data.text());
        } else {
          messageData = JSON.parse(event.data);
        }
      } catch (e) {
        console.error('JSONパースエラー:', e);
        return;
      }

      if (isPracticeMode && messageData.type === 'coach_advice' && messageData.advice) {
        showCoachAdvice(messageData.advice);
      }

      if (messageData.type === 'evaluation' && messageData.result) {
        showEvaluation(messageData.result);
        if (ws) {
          ws.close();
          ws = null;
        }
      }

      if (messageData.message && !messageData.text && !messageData.audio_chunks) {
        interviewerText.textContent = messageData.message;
      }

      if (messageData.text && messageData.text.trim() !== '') {
        if (!isAITalking) {
          currentResponseText = '';
          isAITalking = true;
        }
        currentResponseText += messageData.text;
        interviewerText.textContent = currentResponseText;
      }

      if (messageData.audio_chunks && Array.isArray(messageData.audio_chunks)) {
        setInterviewerMouthState(true);
        for (const chunk of messageData.audio_chunks) {
          if (chunk && chunk.data) {
            player.enqueuePcmChunk(chunk.data);
          }
        }
      }

      if (messageData.turn_complete) {
        avatar.classList.remove('talking');
        isAITalking = false;
        setInterviewerMouthState(false);
        if (player) player.flush();
        userInputText.placeholder = '「🎤 音声入力を始める」を押して話してください。';
      }
    };

    ws.onerror = (err) => {
      console.error('WebSocketエラー:', err);
    };

    ws.onclose = () => {
      console.log('WebSocket切断');
    };
  }

  // --- 音声認識（Web Speech API） ---
  const SpeechRecognition = window.SpeechRecognition || window.webkitSpeechRecognition;
  let recognition = null;

  if (SpeechRecognition) {
    recognition = new SpeechRecognition();
    recognition.lang = 'ja-JP';
    recognition.interimResults = true;
    recognition.continuous = false;

    recognition.onresult = (event) => {
      let transcript = '';
      for (let i = event.resultIndex; i < event.results.length; i++) {
        transcript += event.results[i][0].transcript;
      }
      userInputText.value = transcript;
    };

    recognition.onend = () => {
      btnStartSpeech.disabled = false;
      btnStopSpeech.disabled = true;
    };
  } else {
    btnStartSpeech.disabled = true;
    userInputText.placeholder = 'お使いのブラウザは音声認識に対応していません。手動で入力してください。';
  }

  // 「面接を開始する」ボタンが押されたとき
  if (startInterviewBtn) {
    startInterviewBtn.addEventListener('click', () => {
      startInterviewBtn.style.display = 'none';
      interviewControls.style.display = 'flex';
      connectWebSocket();
    });
  }

  // 音声入力開始
  if (btnStartSpeech) {
    btnStartSpeech.addEventListener('click', () => {
      if (recognition) {
        userInputText.value = '';
        try {
          recognition.start();
          btnStartSpeech.disabled = true;
          btnStopSpeech.disabled = false;
        } catch (e) {
          console.error(e);
        }
      }
    });
  }

  // 音声入力停止
  if (btnStopSpeech) {
    btnStopSpeech.addEventListener('click', () => {
      if (recognition) {
        recognition.stop();
        btnStartSpeech.disabled = false;
        btnStopSpeech.disabled = true;
      }
    });
  }

  // 「送信して回答する」ボタン
  if (btnSendAnswer) {
    btnSendAnswer.addEventListener('click', () => {
      const textToSend = userInputText.value.trim();
      if (!textToSend) {
        alert('送信するテキストを入力するか、音声入力を行ってください。');
        return;
      }

      if (!ws || ws.readyState !== WebSocket.OPEN) {
        alert('サーバーと接続されていません。');
        return;
      }

      ws.send(JSON.stringify({
        type: 'text',
        text: textToSend
      }));

      userInputText.value = '';
      interviewerText.textContent = '面接官からの返答を待っています...';
    });
  }

  // 「面接を終了する」ボタン
  if (endCallBtn) {
    endCallBtn.addEventListener('click', () => {
      if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: 'stop' }));
      }
    });
  }
});
