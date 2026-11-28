'use strict';

(() => {
  const { labels, patterns } = window.oxidizedLocaleCatalog;
  const arabic = document.documentElement.lang === 'ar';
  const phrases = patterns.map(([pattern, message]) => [new RegExp(pattern), message]);

  function translate(value) {
    if (!arabic) return value;

    const key = value.trim();
    if (Object.hasOwn(labels, key)) {
      return value.replace(key, () => labels[key]);
    }

    const phrase = phrases.find(([pattern]) => pattern.test(key));
    return phrase ? value.replace(key, () => key.replace(phrase[0], phrase[1])) : value;
  }

  window.oxidizedLocale = translate;
  if (!arabic) {
    document.getElementById('language-switch').textContent = labels.Arabic;
    return;
  }

  const walker = document.createTreeWalker(document.documentElement, NodeFilter.SHOW_TEXT);
  while (walker.nextNode()) {
    const node = walker.currentNode;
    if (!node.parentElement.closest('script, style')) node.nodeValue = translate(node.nodeValue);
  }
  document.querySelectorAll('[aria-label]').forEach((node) => {
    node.setAttribute('aria-label', translate(node.getAttribute('aria-label')));
  });
})();
