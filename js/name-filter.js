/**
 * Basic age-friendly name filter for parlor / clan names.
 * Catches common swears + simple leetspeak / spacer bypasses.
 * Not perfect — keep the list maintainable and prefer false negatives
 * over nuking innocent words when unsure.
 */
(function (global) {
  'use strict';

  // Keep this list plain / common. Add words as needed.
  const BLOCKED = [
    'ass', 'asses', 'asshole', 'assholes',
    'bastard', 'bitch', 'bitches', 'bollocks', 'boob', 'boobs',
    'cock', 'cocks', 'cocksucker', 'coon',
    'cum', 'cunt', 'cunts',
    'damn', 'dick', 'dicks', 'dickhead', 'dildo', 'dyke',
    'fag', 'faggot', 'faggots', 'fags', 'fuck', 'fucker', 'fuckers',
    'fucking', 'fucks', 'fuckface', 'fuckhead',
    'goddamn', 'hell',
    'jerkoff', 'jizz',
    'kike',
    'milf', 'motherfucker', 'motherfuckers',
    'nazi', 'nigga', 'nigger', 'niggers', 'nutsack',
    'penis', 'piss', 'prick', 'pussy',
    'rape', 'rapist',
    'sex', 'shit', 'shits', 'shithead', 'slut', 'sluts',
    'tit', 'tits', 'twat',
    'vagina', 'wank', 'wanker', 'whore', 'whores',
  ];

  // Short tokens that only match as whole words (avoid "assassin", "cocktail", "Scunthorpe")
  const SHORT_WHOLE = new Set([
    'ass', 'cum', 'fag', 'sex', 'tit', 'hell', 'damn', 'cock', 'dick', 'piss', 'shit',
  ]);

  const LEET = {
    '0': 'o', '1': 'i', '3': 'e', '4': 'a', '5': 's', '7': 't', '8': 'b',
    '@': 'a', '$': 's', '!': 'i', '+': 't',
  };

  function normalize(raw) {
    let s = String(raw || '').toLowerCase();
    s = s.replace(/[\u200B-\u200D\uFEFF]/g, '');
    let out = '';
    for (let i = 0; i < s.length; i++) {
      const ch = s[i];
      if (LEET[ch]) out += LEET[ch];
      else if (/[a-z]/.test(ch)) out += ch;
      else if (/[0-9]/.test(ch)) out += ch;
      else out += ' ';
    }
    return out.replace(/\s+/g, ' ').trim();
  }

  function collapse(normalized) {
    return normalized.replace(/[^a-z]/g, '');
  }

  function tokens(normalized) {
    return normalized.split(' ').filter(Boolean);
  }

  function containsBlocked(raw) {
    const norm = normalize(raw);
    if (!norm) return { bad: false };
    const parts = tokens(norm);
    const joined = collapse(norm);

    for (const word of BLOCKED) {
      const wholeOnly = SHORT_WHOLE.has(word);
      for (const t of parts) {
        if (t === word) return { bad: true, word };
        if (!wholeOnly && t.indexOf(word) !== -1 && t.length <= word.length + 3) {
          // "fucking", "assholex" style — allow longer compound only for long roots
          if (word.length >= 4) return { bad: true, word };
        }
      }
      if (!wholeOnly && word.length >= 4 && joined.indexOf(word) !== -1) {
        return { bad: true, word };
      }
      // Spaced / punctuated bypass: f u c k → fuck after collapse
      if (wholeOnly && joined.indexOf(word) !== -1) {
        // Only if it appears as its own run (already collapsed). Short words still risk
        // "assassin" → ass. Guard: require separators in original OR exact token match (done above).
        // Skip collapsed short matches entirely.
        continue;
      }
    }
    return { bad: false };
  }

  function isClean(raw) {
    return !containsBlocked(raw).bad;
  }

  /**
   * @returns {{ ok: boolean, name?: string, message?: string }}
   */
  function validate(raw, opts) {
    const max = (opts && opts.max) || 22;
    const label = (opts && opts.label) || 'name';
    const trimmed = String(raw || '').trim().replace(/\s+/g, ' ').slice(0, max);
    if (!trimmed) {
      return { ok: false, message: 'Please enter a ' + label + '.' };
    }
    if (!/[a-zA-Z]/.test(trimmed)) {
      return { ok: false, message: 'Please use some letters in your ' + label + '.' };
    }
    if (!isClean(trimmed)) {
      return {
        ok: false,
        message: 'Please pick a friendlier ' + label + '. Keep Scoop Stack age-friendly.',
      };
    }
    return { ok: true, name: trimmed };
  }

  global.ScoopNameFilter = {
    normalize,
    isClean,
    validate,
    containsBlocked,
  };
})(typeof window !== 'undefined' ? window : globalThis);
