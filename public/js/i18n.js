const translations = {};

function getSavedLang() {
  return localStorage.getItem('app_language') || 'ja';
}

function applyTranslationsToDOM(dict) {
  if (!dict) return;

  document.querySelectorAll('[data-i18n]').forEach((el) => {
    const key = el.getAttribute('data-i18n');
    const text = getNestedValue(dict, key);
    if (text !== undefined && text !== null) {
      el.textContent = text;
    }
  });

  document.querySelectorAll('[data-i18n-html]').forEach((el) => {
    const key = el.getAttribute('data-i18n-html');
    const html = getNestedValue(dict, key);
    if (html !== undefined && html !== null) {
      el.innerHTML = html;
    }
  });

  document.querySelectorAll('[data-i18n-placeholder]').forEach((el) => {
    const key = el.getAttribute('data-i18n-placeholder');
    const text = getNestedValue(dict, key);
    if (text !== undefined && text !== null) {
      el.setAttribute('placeholder', text);
    }
  });
}

window.setLanguage = async function (lang) {
  console.log('i18n: setLanguageが呼ばれました ->', lang);
  try {
    if (!translations[lang]) {
      console.log(`i18n: /locales/${lang}.json を取得しに行きます...`);
      const response = await fetch(`/locales/${lang}.json?t=${Date.now()}`, {
        cache: 'no-store'
      });
      if (!response.ok) {
        throw new Error(`HTTP error! status: ${response.status}`);
      }
      translations[lang] = await response.json();
      console.log('i18n: JSONの取得に成功しました', translations[lang]);
    }

    const dict = translations[lang];
    applyTranslationsToDOM(dict);

    localStorage.setItem('app_language', lang);

    const langSelect = document.getElementById('language-select');
    if (langSelect) {
      langSelect.value = lang;
    }

    document.documentElement.lang = lang;
    window.dispatchEvent(new CustomEvent('languageChanged', { detail: { lang, dict } }));
    console.log('i18n: 言語の切り替えが完了しました ->', lang);
  } catch (error) {
    console.error('i18n: 言語ファイルの読み込みに失敗しました:', error);
  }
};

function getNestedValue(obj, path) {
  if (!obj || !path) return undefined;
  return path
    .split('.')
    .reduce((acc, part) => (acc && acc[part] !== undefined ? acc[part] : undefined), obj);
}

window.getI18nText = function (key) {
  const currentLang = getSavedLang();
  const dict = translations[currentLang];
  const val = getNestedValue(dict, key);
  return val !== undefined && val !== null ? val : key;
};

function initI18n() {
  const lang = getSavedLang();
  console.log('i18n: 初期化実行 (言語: ' + lang + ')');
  window.setLanguage(lang);
}

document.addEventListener('DOMContentLoaded', initI18n);

window.addEventListener('pageshow', (event) => {
  if (event.persisted) {
    console.log('i18n: ページがキャッシュから復元されました。言語を再適用します。');
    initI18n();
  }
});
