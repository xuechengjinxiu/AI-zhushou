const TOPICS = ['全部', 'AI 基础', '提示词', '智能体', '工具实践', '创意生成', '开源模型', '行业动态', '研究前沿'];
const TOPIC_KEYS = ['all', ...TOPICS.slice(1)];
const state = {
  tab: 'recommend', topic: 'all', items: [], current: 0,
  liked: new Set(JSON.parse(localStorage.getItem('aiDailyLiked') || '[]')),
  saved: new Set(JSON.parse(localStorage.getItem('aiDailySaved') || '[]')),
  clientId: localStorage.getItem('aiDailyClient') || crypto.randomUUID(),
};
localStorage.setItem('aiDailyClient', state.clientId);

const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const escapeHtml = (value = '') => String(value).replace(/[&<>"']/g, char => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[char]));
const icons = () => window.lucide?.createIcons({attrs: {'stroke-width': 2}});
const kindText = (kind, submissionId = '') => submissionId ? (kind === 'video' ? '社区视频' : '社区图文') : ({video:'视频教程',article:'来源资讯',guide:'知识卡片'})[kind] || '内容';
const prettyDate = value => {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return '';
  const days = Math.floor((Date.now() - date.getTime()) / 86400000);
  if (days === 0) return '今天';
  if (days === 1) return '昨天';
  return new Intl.DateTimeFormat('zh-CN', {month:'short', day:'numeric'}).format(date);
};

function remember(name, values) {
  localStorage.setItem(name, JSON.stringify([...values]));
}

function event(item, action) {
  fetch('/api/events', {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({client_id:state.clientId, content_id:item.id, action})}).catch(() => {});
}

function toast(message) {
  const el = $('#toast');
  el.textContent = message;
  el.classList.add('show');
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => el.classList.remove('show'), 2400);
}

function renderTopics() {
  $('#topic-strip').innerHTML = TOPICS.map((label, index) => `<button class="topic-chip ${state.topic === TOPIC_KEYS[index] ? 'active' : ''}" data-topic="${escapeHtml(TOPIC_KEYS[index])}">${label}</button>`).join('');
  $('#topic-list').innerHTML = TOPICS.slice(1).map(label => `<button data-topic="${escapeHtml(label)}"><span>${label}</span><i data-lucide="arrow-up-right"></i></button>`).join('');
  icons();
}

function card(item, index) {
  const isVideo = item.kind === 'video' && item.video_url;
  const hasImage = Boolean(item.image_url);
  const media = isVideo
    ? `<video class="card-media" src="${escapeHtml(item.video_url)}" poster="${escapeHtml(item.poster_url)}" preload="metadata" playsinline muted loop></video>`
    : hasImage
      ? `<img class="card-media" src="${escapeHtml(item.image_url)}" alt="" loading="lazy" onerror="this.style.display='none'">`
      : `<div class="card-art"><div class="art-corner"></div><div class="art-number">${String(index + 1).padStart(2,'0')}</div><div class="art-word">${escapeHtml(item.topic)}</div><div class="art-foot">AI DAILY / KNOWLEDGE FEED</div></div>`;
  return `<article class="feed-card ${escapeHtml(item.kind)} ${hasImage ? '' : 'no-image'}" data-id="${escapeHtml(item.id)}" aria-label="${escapeHtml(item.title)}">
    ${media}<div class="media-tint"></div>
    <div class="card-top"><span class="source-badge"><i data-lucide="${item.submission_id ? 'user-round' : item.kind === 'article' ? 'link-2' : 'sparkles'}"></i>${escapeHtml(item.source)}</span><span class="card-type">${kindText(item.kind, item.submission_id)}</span></div>
    <div class="card-bottom"><div class="card-kicker">${escapeHtml(item.topic)} ${item.level ? ' / ' + escapeHtml(item.level) : ''}</div><h2 class="card-title">${escapeHtml(item.title)}</h2><p class="card-summary">${escapeHtml(item.summary)}</p>
      <div class="card-meta"><span>${prettyDate(item.published_at)}</span>${isVideo ? `<span>${item.duration} 秒</span>` : ''}<span>${kindText(item.kind, item.submission_id)}</span></div>
      <button class="card-cta" data-action="detail" data-id="${escapeHtml(item.id)}">${item.submission_id ? '查看投稿内容' : item.kind === 'article' ? '查看内容与来源' : '查看知识笔记'} <i data-lucide="arrow-up-right"></i></button></div>
    <div class="action-rail"><button class="rail-button ${state.liked.has(item.id) ? 'active' : ''}" data-action="like" data-id="${escapeHtml(item.id)}" aria-label="${state.liked.has(item.id) ? '取消喜欢' : '喜欢'}" title="喜欢"><span class="rail-icon"><i data-lucide="heart"></i></span><span>喜欢</span></button>
      <button class="rail-button ${state.saved.has(item.id) ? 'active' : ''}" data-action="save" data-id="${escapeHtml(item.id)}" aria-label="${state.saved.has(item.id) ? '取消收藏' : '收藏'}" title="收藏"><span class="rail-icon"><i data-lucide="bookmark"></i></span><span>收藏</span></button>
      <button class="rail-button" data-action="share" data-id="${escapeHtml(item.id)}" aria-label="分享" title="分享"><span class="rail-icon"><i data-lucide="share-2"></i></span><span>分享</span></button>
      ${isVideo ? `<button class="rail-button" data-action="audio" data-id="${escapeHtml(item.id)}" aria-label="开启声音" title="开启声音"><span class="rail-icon"><i data-lucide="volume-x"></i></span><span>声音</span></button>` : ''}
    </div></article>`;
}

let observer;
function renderFeed() {
  const visible = state.tab === 'saved' ? state.items.filter(item => state.saved.has(item.id)) : state.items;
  const scroll = $('#feed-scroll');
  observer?.disconnect();
  if (!visible.length) {
    scroll.innerHTML = `<div class="empty-state"><i data-lucide="${state.tab === 'saved' ? 'bookmark' : 'search-x'}"></i><h2>${state.tab === 'saved' ? '还没有收藏内容' : '这里暂时没有内容'}</h2><p>${state.tab === 'saved' ? '浏览内容时，点击书签即可保存。' : '试试其他话题，或者稍后再来。'}</p><button data-action="reset">浏览推荐</button></div>`;
    $('#feed-counter').textContent = '';
    icons(); return;
  }
  scroll.innerHTML = visible.map(card).join('');
  state.current = 0;
  $('#feed-counter').textContent = `01 / ${String(visible.length).padStart(2, '0')}`;
  icons();
  observer = new IntersectionObserver(entries => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue;
      const id = entry.target.dataset.id;
      state.current = visible.findIndex(item => item.id === id);
      $('#feed-counter').textContent = `${String(state.current + 1).padStart(2,'0')} / ${String(visible.length).padStart(2,'0')}`;
      $$('.feed-card video').forEach(video => {
        if (video.closest('.feed-card') === entry.target) video.play().catch(() => {});
        else {video.pause(); video.muted = true;}
      });
      const item = visible[state.current];
      if (item && !entry.target.dataset.seen) {event(item, 'view'); entry.target.dataset.seen = '1';}
    }
  }, {root:scroll, threshold:0.65});
  $$('.feed-card', scroll).forEach(el => observer.observe(el));
  $$('video', scroll).forEach(el => el.addEventListener('ended', () => {
    const item = visible.find(row => row.id === el.closest('.feed-card').dataset.id);
    if (item) event(item, 'complete');
  }));
  scroll.scrollTop = 0;
}

function setActive() {
  $$('[data-tab]').forEach(el => {el.classList.toggle('active', el.dataset.tab === (state.tab === 'saved' ? '' : state.tab)); el.setAttribute('aria-selected', el.classList.contains('active'));});
  $$('[data-view]').forEach(el => el.classList.toggle('active', el.dataset.view === state.tab));
  renderTopics();
}

async function loadFeed() {
  const url = new URL('/api/feed', location.origin);
  url.searchParams.set('tab', state.tab === 'saved' ? 'recommend' : state.tab);
  url.searchParams.set('topic', state.topic);
  url.searchParams.set('client_id', state.clientId);
  if (state.tab === 'saved') url.searchParams.set('ids', [...state.saved].slice(0, 100).join(','));
  try {
    const response = await fetch(url);
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const data = await response.json();
    state.items = data.items;
    const counts = data.status.counts || {};
    $('#article-count').textContent = counts.article || 0;
    $('#lesson-count').textContent = (counts.video || 0) + (counts.guide || 0);
    $('#today-label').textContent = data.status.last_run?.run_date ? `${data.status.last_run.run_date} 已更新` : '今日新知';
    renderFeed();
  } catch {
    $('#feed-scroll').innerHTML = '<div class="empty-state"><h2>内容暂时无法加载</h2><p>请检查服务是否正在运行。</p><button data-action="retry">重试</button></div>';
  }
}

function showDetail(item) {
  const article = item.kind === 'article';
  const dialog = $('#detail-dialog');
  $('#detail-content').innerHTML = `<div class="detail-inner"><div class="detail-header"><span>${escapeHtml(item.topic)} / ${kindText(item.kind, item.submission_id)}</span><button class="icon-button" data-close="detail-dialog" aria-label="关闭" title="关闭"><i data-lucide="x"></i></button></div>
    <h2>${escapeHtml(item.title)}</h2><p class="detail-summary">${escapeHtml(item.summary)}</p>
    ${item.body ? `<div class="detail-section"><h3>正文</h3><p>${escapeHtml(item.body)}</p></div>` : item.takeaway ? `<div class="detail-section"><h3>${article ? '内容摘要' : '今日要点'}</h3><p>${escapeHtml(item.takeaway)}</p></div>` : ''}
    ${item.example ? `<div class="detail-section"><h3>动手试试</h3><p>${escapeHtml(item.example)}</p></div>` : ''}
    <div class="detail-footer">${article && item.source_url ? `<a href="${escapeHtml(item.source_url)}" target="_blank" rel="noopener noreferrer" data-source-id="${escapeHtml(item.id)}">阅读原文 <i data-lucide="external-link"></i></a>` : ''}<button data-action="save" data-id="${escapeHtml(item.id)}"><i data-lucide="bookmark"></i>${state.saved.has(item.id) ? '已收藏' : '收藏这条'}</button></div>
    <div class="source-line">${item.submission_id ? `投稿：${escapeHtml(item.source)} · 审核通过后发布于 ${prettyDate(item.published_at)}。` : article ? `来源：${escapeHtml(item.source)} · 发布：${prettyDate(item.published_at)}。请以原文为准。` : '由 AI 日课编辑制作的基础教程。'}</div></div>`;
  icons(); dialog.showModal();
}

function showAbout() {
  $('#detail-content').innerHTML = `<div class="detail-inner"><div class="detail-header"><span>ABOUT / AI DAILY</span><button class="icon-button" data-close="detail-dialog" aria-label="关闭" title="关闭"><i data-lucide="x"></i></button></div><h2>AI 日课</h2><p class="detail-summary">每天用几分钟，了解 AI 的新进展，也把一个概念真正学会。</p><div class="detail-section"><h3>资讯</h3><p>来自公开 RSS 源，保留来源与原文链接。摘要来自源站，重要信息请回到原文核对。</p></div><div class="detail-section"><h3>教程与投稿</h3><p>编辑制作的短课与用户投稿分开标注。用户投稿先经人工审核，通过后进入最新内容。</p></div><div class="detail-section"><h3>推荐</h3><p>基于当前浏览器的喜欢、收藏与浏览偏好调整话题顺序。收藏仅保存在此设备。</p></div></div>`;
  icons(); $('#detail-dialog').showModal();
}

async function search(query) {
  const results = $('#search-results');
  if (!query.trim()) {results.innerHTML = '<p class="search-hint">输入关键词，查找课程、资讯或来源。</p>'; return;}
  try {
    const url = new URL('/api/feed', location.origin); url.searchParams.set('q', query.trim());
    const data = await (await fetch(url)).json();
    results.innerHTML = data.items.length ? data.items.slice(0, 20).map(item => `<button class="search-result" data-search-id="${escapeHtml(item.id)}"><span>${escapeHtml(item.topic)} · ${kindText(item.kind, item.submission_id)} · ${escapeHtml(item.source)}</span><strong>${escapeHtml(item.title)}</strong></button>`).join('') : '<p class="search-hint">没有找到相关内容。</p>';
    search.items = data.items;
  } catch {results.innerHTML = '<p class="search-hint">搜索暂时不可用。</p>';}
}

async function handleAction(action, id, button) {
  const item = state.items.find(row => row.id === id) || search.items?.find(row => row.id === id);
  if (action === 'retry') return loadFeed();
  if (action === 'reset') {state.topic = 'all'; state.tab = 'recommend'; setActive(); return loadFeed();}
  if (!item) return;
  if (action === 'detail') return showDetail(item);
  if (action === 'like' || action === 'save') {
    const set = action === 'like' ? state.liked : state.saved;
    const wasSet = set.has(id);
    wasSet ? set.delete(id) : set.add(id);
    remember(action === 'like' ? 'aiDailyLiked' : 'aiDailySaved', set);
    if (!wasSet) event(item, action);
    $$(`[data-action="${action}"][data-id="${CSS.escape(id)}"]`).forEach(el => {
      el.classList.toggle('active', !wasSet);
      el.setAttribute('aria-label', `${wasSet ? '取消' : ''}${action === 'like' ? '喜欢' : '收藏'}`);
      if (!el.classList.contains('rail-button')) el.innerHTML = `<i data-lucide="bookmark"></i>${wasSet ? '收藏这条' : '已收藏'}`;
    });
    icons(); toast(action === 'save' ? (wasSet ? '已取消收藏' : '已加入收藏') : (wasSet ? '已取消喜欢' : '已标记喜欢'));
    if (state.tab === 'saved' && action === 'save') renderFeed();
  }
  if (action === 'audio') {
    const video = button.closest('.feed-card')?.querySelector('video');
    if (!video) return;
    video.muted = !video.muted;
    video.play().catch(() => {});
    button.querySelector('.rail-icon').innerHTML = `<i data-lucide="${video.muted ? 'volume-x' : 'volume-2'}"></i>`;
    button.title = video.muted ? '开启声音' : '静音'; icons();
  }
  if (action === 'share') {
    const url = item.source_url || location.href;
    try {
      if (navigator.share) await navigator.share({title:item.title, text:item.summary, url});
      else {await navigator.clipboard.writeText(`${item.title}\n${url}`); toast('链接已复制');}
    } catch (error) {if (error.name !== 'AbortError') toast('分享暂时不可用');}
  }
}

document.addEventListener('click', async eventClick => {
  const close = eventClick.target.closest('[data-close]');
  if (close) return $(`#${close.dataset.close}`).close();
  const open = eventClick.target.closest('[data-open]');
  if (open?.dataset.open === 'submit') return openSubmit();
  const submitKind = eventClick.target.closest('[data-submit-kind]');
  if (submitKind) return setSubmitKind(submitKind.dataset.submitKind);
  if (eventClick.target.closest('[data-show-latest]')) {$('#submit-dialog').close(); state.tab = 'latest'; state.topic = 'all'; setActive(); return loadFeed();}
  const tab = eventClick.target.closest('[data-tab], [data-view]');
  if (tab) {state.tab = tab.dataset.tab || tab.dataset.view; state.topic = 'all'; setActive(); return loadFeed();}
  const topic = eventClick.target.closest('[data-topic]');
  if (topic) {state.topic = topic.dataset.topic; state.tab = 'recommend'; setActive(); return loadFeed();}
  const action = eventClick.target.closest('[data-action]');
  if (action) return handleAction(action.dataset.action, action.dataset.id, action);
  const result = eventClick.target.closest('[data-search-id]');
  if (result) {const item = search.items?.find(row => row.id === result.dataset.searchId); $('#search-dialog').close(); if (item) showDetail(item);}
  const source = eventClick.target.closest('[data-source-id]');
  if (source) {const item = state.items.find(row => row.id === source.dataset.sourceId); if (item) event(item, 'open');}
});

$('#search-button').addEventListener('click', openSearch);
$('#insights-search').addEventListener('click', openSearch);
$('#about-button').addEventListener('click', showAbout);
function openSearch() {$('#search-dialog').showModal(); $('#search-input').focus(); search('');}
let searchTimer;
$('#search-input').addEventListener('input', eventInput => {clearTimeout(searchTimer); searchTimer = setTimeout(() => search(eventInput.target.value), 200);});
$$('dialog').forEach(dialog => dialog.addEventListener('click', eventClick => {if (eventClick.target === dialog) dialog.close();}));

const submitDialog = $('#submit-dialog');
const submitForm = $('#submit-form');
let previewUrl;
function setSubmitKind(kind) {
  $('#submit-kind').value = kind;
  $$('[data-submit-kind]').forEach(button => button.classList.toggle('active', button.dataset.submitKind === kind));
  $('#body-field').hidden = kind !== 'article';
  $('#submit-body').required = kind === 'article';
  $('#submit-media').accept = kind === 'article' ? 'image/png,image/jpeg,image/webp' : 'video/mp4,video/quicktime,video/webm';
  $('#media-title').textContent = kind === 'article' ? '添加图片' : '添加视频';
  $('#media-hint').textContent = kind === 'article' ? 'PNG、JPEG、WebP，最大 10 MB' : 'MP4、MOV、WebM，最长 10 分钟，最大 100 MB';
  $('#submit-media').value = '';
  clearPreview();
  icons();
}
function clearPreview() {
  if (previewUrl) URL.revokeObjectURL(previewUrl);
  previewUrl = undefined;
  $('#submit-preview').hidden = true;
  $('#submit-preview').innerHTML = '';
}
function openSubmit() {
  $('#submit-error').textContent = '';
  submitDialog.showModal();
  renderMySubmissions();
}
$('#submit-media').addEventListener('change', eventInput => {
  clearPreview();
  const file = eventInput.target.files?.[0];
  if (!file) return;
  previewUrl = URL.createObjectURL(file);
  $('#submit-preview').innerHTML = $('#submit-kind').value === 'article'
    ? `<img src="${previewUrl}" alt="投稿图片预览"><span>${escapeHtml(file.name)}</span>`
    : `<video src="${previewUrl}" controls playsinline preload="metadata"></video><span>${escapeHtml(file.name)}</span>`;
  $('#submit-preview').hidden = false;
});
submitDialog.addEventListener('close', clearPreview);
submitForm.addEventListener('submit', async eventSubmit => {
  eventSubmit.preventDefault();
  const button = $('#submit-send');
  const error = $('#submit-error');
  const file = $('#submit-media').files?.[0];
  if (!file) return;
  const max = $('#submit-kind').value === 'video' ? 100 : 10;
  if (file.size > max * 1024 * 1024) {error.textContent = `文件不能超过 ${max} MB`; return;}
  button.disabled = true;
  button.innerHTML = '正在处理投稿…';
  error.textContent = '';
  try {
    const response = await fetch('/api/submissions', {method:'POST', body:new FormData(submitForm)});
    const data = await response.json();
    if (!response.ok) throw new Error(typeof data.detail === 'string' ? data.detail : '投稿失败，请检查内容后重试');
    const saved = JSON.parse(localStorage.getItem('aiDailySubmissions') || '[]');
    saved.unshift({id:data.id, receipt:data.receipt});
    localStorage.setItem('aiDailySubmissions', JSON.stringify(saved.slice(0, 20)));
    submitForm.reset(); setSubmitKind('article');
    toast('已提交，等待审核');
    await renderMySubmissions();
  } catch (failure) {error.textContent = failure.message || '投稿失败，请稍后重试';}
  finally {button.disabled = false; button.innerHTML = '提交审核 <i data-lucide="arrow-right"></i>'; icons();}
});
async function renderMySubmissions() {
  const list = $('#my-submissions-list');
  const saved = JSON.parse(localStorage.getItem('aiDailySubmissions') || '[]').slice(0, 20);
  if (!saved.length) {list.innerHTML = '<p>还没有投稿记录。</p>'; return;}
  try {
    const response = await fetch('/api/submissions/status', {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({items:saved})});
    if (!response.ok) throw new Error('status unavailable');
    const data = await response.json();
    const labels = {pending:'待审核', approved:'已通过', rejected:'未通过'};
    list.innerHTML = data.items.map(item => `<div class="submission-row"><div><strong>${escapeHtml(item.title)}</strong><small>${item.kind === 'video' ? '视频教程' : '图文教程'} · ${prettyDate(item.submitted_at)}</small>${item.review_note ? `<p>${escapeHtml(item.review_note)}</p>` : ''}</div><span class="submission-status ${item.status}">${labels[item.status] || item.status}</span></div>`).join('') || '<p>暂无可查询的投稿。</p>';
    if (data.items.some(item => item.status === 'approved')) list.insertAdjacentHTML('beforeend', '<button class="view-latest" data-show-latest>查看最新内容 <i data-lucide="arrow-right"></i></button>');
    icons();
  } catch {list.innerHTML = '<p>审核状态暂时无法加载。</p>';}
}

renderTopics(); setActive(); loadFeed();
