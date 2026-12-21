(() => {
  const doc = document.documentElement;
  doc.classList.add('js');
  const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;

  // Entrances: the parts of each section rise in turn, once.
  const groups = new Map();
  document.querySelectorAll('.reveal').forEach((el) => {
    const host = el.closest('section, header, .menu') || document.body;
    const list = groups.get(host) || [];
    el.style.setProperty('--d', `${Math.min(list.length, 6) * 75}ms`);
    list.push(el);
    groups.set(host, list);
  });
  if ('IntersectionObserver' in window && !reduce) {
    const io = new IntersectionObserver((entries) => {
      entries.forEach((e) => { if (e.isIntersecting) { e.target.classList.add('in'); io.unobserve(e.target); } });
    }, { rootMargin: '0px 0px -8% 0px', threshold: 0.12 });
    document.querySelectorAll('.reveal').forEach((el) => io.observe(el));
  } else {
    document.querySelectorAll('.reveal').forEach((el) => el.classList.add('in'));
  }

  // The stage that stays: its scene follows the section being read.
  const scenes = [...document.querySelectorAll('.view')];
  const show = (name) => scenes.forEach((s) => s.classList.toggle('on', s.dataset.view === name));
  const marks = [
    [document.getElementById('top'), 'recording'],
    ...[...document.querySelectorAll('[data-stage]')].map((el) => [el, el.dataset.stage]),
  ];
  if ('IntersectionObserver' in window) {
    const so = new IntersectionObserver((entries) => {
      entries.forEach((e) => {
        if (e.isIntersecting) {
          const hit = marks.find(([el]) => el === e.target);
          if (hit) show(hit[1]);
        }
      });
    }, { rootMargin: '-45% 0px -45% 0px' });
    marks.forEach(([el]) => el && so.observe(el));
  }

  // Showcase: the output index.
  const tabs = [...document.querySelectorAll('.show-index [role=tab]')];
  const select = (tab) => {
    tabs.forEach((t) => {
      const on = t === tab;
      t.setAttribute('aria-selected', on);
      t.tabIndex = on ? 0 : -1;
      const panel = document.getElementById(t.getAttribute('aria-controls'));
      panel.hidden = !on;
      panel.classList.toggle('on', on);
    });
  };
  tabs.forEach((t, i) => {
    t.addEventListener('click', () => select(t));
    t.addEventListener('keydown', (e) => {
      const d = e.key === 'ArrowDown' || e.key === 'ArrowRight' ? 1 : e.key === 'ArrowUp' || e.key === 'ArrowLeft' ? -1 : 0;
      if (!d) return;
      e.preventDefault();
      const n = tabs[(i + d + tabs.length) % tabs.length];
      n.focus(); select(n);
    });
  });
  select(tabs[0]);

  // The live thing: name a voice, and every line and task follows.
  const who = document.getElementById('who');
  const names = document.querySelectorAll('.who');
  who.addEventListener('input', () => {
    const v = who.value.trim().replace(/[<>"]/g, '') || 'Speaker 2';
    names.forEach((n) => { n.textContent = v; });
  });

  // How it works: drag through the stages.
  const stages = [
    { name: 'Collect', clause: 'First, collect it', text: 'Your Mac or your iPhone connects to the recorder when it is in range, and copies the audio in the background, also with the window closed.',
      body: '<div class="dev-name">Limitless Pendant</div><div class="ui-kv"><span>Connection</span><b class="ok">Connected</b></div><div class="ui-kv"><span>Copying</span><b>Page 61 of 84</b></div><div class="bar-prog"><i style="width:73%"></i></div>' },
    { name: 'Check', clause: 'Then, check each page', text: 'Each raw page is hash-checked and written to your Mac before anything reads it. A page that is missing or unreadable stops the sync, and nothing is deleted.',
      body: '<div class="dev-name">Last sync</div><div class="ui-kv"><span>Pages copied</span><b>84</b></div><div class="ui-kv"><span>Hash checked</span><b>84</b></div><div class="ui-kv"><span>Written to disk</span><b>84</b></div><div class="ui-kv"><span>Unreadable</span><b>0</b></div>' },
    { name: 'Transcribe', clause: 'Next, write it down', text: 'whisper.cpp transcribes the chat on your Mac, in each language you speak. FluidAudio labels who spoke when, and voices you named before get their names.',
      body: '<div class="dev-name">Planning the garden</div><div class="ui-kv"><span>Transcribing on this Mac</span><b>62%</b></div><div class="bar-prog"><i style="width:62%"></i></div><div class="ui-kv"><span>Languages</span><b>English, Hindi</b></div><div class="ui-kv"><span>Speakers found</span><b>2</b></div>' },
    { name: 'Sum up', clause: 'Last, sum it up', text: 'Each recording gets a title, its decisions, action items with an owner and a link to the line, and the questions left open.',
      body: '<div class="dev-name">Planning the garden</div><div class="ui-kv"><span>Decisions</span><b>2</b></div><div class="ui-kv"><span>Action items</span><b>2</b></div><div class="ui-kv"><span>Open questions</span><b>1</b></div><div class="ui-kv"><span>Made by</span><b>Apple Intelligence</b></div>' },
  ];
  const range = document.getElementById('stage-range');
  const clause = document.getElementById('clause');
  const text = document.getElementById('how-text');
  const body = document.getElementById('how-body');
  const labels = document.querySelectorAll('.how-names span');
  let timer;
  const setStage = (i, instant) => {
    const s = stages[i];
    range.setAttribute('aria-valuetext', s.name);
    document.getElementById('track').style.setProperty('--p', `${(i / 3) * 100}%`);
    labels.forEach((l, j) => l.classList.toggle('on', j === i));
    const swap = () => { clause.textContent = s.clause; text.textContent = s.text; body.innerHTML = s.body; [clause, text, body].forEach((n) => { n.style.opacity = 1; }); };
    if (instant || reduce) return swap();
    [clause, text, body].forEach((n) => { n.style.opacity = 0; n.style.transition = 'opacity .2s'; });
    clearTimeout(timer); timer = setTimeout(swap, 200);
  };
  range.addEventListener('input', () => setStage(+range.value));
  setStage(0, true);

  // The closing dialog: real choices.
  document.querySelectorAll('.dialog .seg').forEach((seg) => {
    const opts = [...seg.querySelectorAll('[role=radio]')];
    opts.forEach((o) => o.addEventListener('click', () => {
      opts.forEach((x) => { const on = x === o; x.classList.toggle('on', on); x.setAttribute('aria-checked', on); });
      const note = document.getElementById('dialog-note');
      const pick = (label) => [...document.querySelectorAll('.dialog [aria-checked=true]')].some((x) => x.textContent.startsWith(label));
      if (pick('Plaud')) note.textContent = 'Plaud support is in development. Watch the repository to hear when it lands.';
      else if (pick('iPhone')) note.textContent = 'The iPhone collects while you are out and sends the audio to your Mac.';
      else note.textContent = 'Your Mac connects to the recorder directly and keeps everything on its disk.';
    }));
  });
})();
