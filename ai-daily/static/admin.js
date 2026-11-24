const $ = selector => document.querySelector(selector);
const $$ = selector => [...document.querySelectorAll(selector)];
const icons = () => window.lucide?.createIcons({attrs: {'stroke-width': 2}});
const escapeHtml = (value = '') => String(value).replace(/[&<>"']/g, char => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[char]));
const formatDate = value => value ? new Intl.DateTimeFormat('zh-CN', {dateStyle:'medium', timeStyle:'short', timeZone:'Asia/Shanghai'}).format(new Date(value)) : '';
const state = {status:'pending', items:[], selected:null};
let listRequest = 0;

async function api(url, options = {}) {
  const response = await fetch(url, {credentials:'same-origin', cache:'no-store', ...options});
  const data = await response.json().catch(() => ({}));
  if (!response.ok) {
    const error = new Error(typeof data.detail === 'string' ? data.detail : `请求失败 (${response.status})`);
    error.status = response.status;
    throw error;
  }
  return data;
}

function showLogin() {
  $('#login-view').hidden = false;
  $('#review-view').hidden = true;
  $('#logout-button').hidden = true;
  $('#admin-key').focus();
}

function showReview() {
  $('#login-view').hidden = true;
  $('#review-view').hidden = false;
  $('#logout-button').hidden = false;
  loadSubmissions();
}

function renderList() {
  const list = $('#submission-list');
  if (!state.items.length) {
    list.innerHTML = `<div class="list-state"><i data-lucide="inbox"></i><p>${state.status === 'pending' ? '暂无待审核投稿' : '此分类暂无投稿'}</p></div>`;
    $('#submission-detail').innerHTML = '<div class="detail-empty"><i data-lucide="file-search"></i><p>选择一条投稿查看内容</p></div>';
    icons();
    return;
  }
  list.innerHTML = state.items.map(item => `<button class="review-list-item ${state.selected === item.id ? 'active' : ''}" type="button" data-submission-id="${escapeHtml(item.id)}">
    <span class="item-top"><span class="kind-label">${item.kind === 'video' ? '视频教程' : '图文教程'} · ${escapeHtml(item.topic)}</span><span class="item-date">${formatDate(item.submitted_at)}</span></span>
    <strong>${escapeHtml(item.title)}</strong><span class="item-foot">${escapeHtml(item.author)} · ${item.duration ? `${item.duration} 秒` : '图文'}</span></button>`).join('');
  icons();
}

function renderDetail() {
  const item = state.items.find(row => row.id === state.selected);
  if (!item) return;
  const mediaUrl = `/api/admin/submissions/${encodeURIComponent(item.id)}/media`;
  const media = item.kind === 'video'
    ? `<video src="${mediaUrl}" poster="${mediaUrl}?poster=true" controls playsinline preload="metadata"></video>`
    : `<img src="${mediaUrl}" alt="投稿图片">`;
  $('#submission-detail').innerHTML = `<div class="detail-content">
    <div class="detail-top"><span class="kind-label">${item.kind === 'video' ? '视频教程' : '图文教程'} · ${escapeHtml(item.topic)}</span><small>${formatDate(item.submitted_at)}</small></div>
    <h2>${escapeHtml(item.title)}</h2><p class="detail-summary">${escapeHtml(item.summary)}</p>
    <div class="detail-meta"><span>投稿人：${escapeHtml(item.author)}</span>${item.duration ? `<span>时长：${item.duration} 秒</span>` : ''}</div>
    <div class="media-preview">${media}</div>
    ${item.body ? `<div class="body-copy"><h3>教程正文</h3><p>${escapeHtml(item.body)}</p></div>` : ''}
    ${item.status === 'pending' ? `<div class="review-actions"><label class="note-label">审核备注<textarea id="review-note" maxlength="500" placeholder="驳回时请说明原因"></textarea></label>
      <p class="form-error" id="decision-error" role="alert"></p><div class="action-row"><button class="decision-button approve-button" type="button" data-decision="approved"><i data-lucide="check"></i>通过并发布</button><button class="decision-button reject-button" type="button" data-decision="rejected"><i data-lucide="x"></i>驳回</button></div></div>`
      : `<div class="review-note">${item.status === 'approved' ? '已审核通过并发布到最新列表' : '已驳回'}${item.review_note ? ` · ${escapeHtml(item.review_note)}` : ''}</div>`}
  </div>`;
  icons();
}

async function loadSubmissions(keepSelection = false) {
  const requestId = ++listRequest;
  const requestedStatus = state.status;
  $('#review-error').textContent = '';
  $('#submission-list').innerHTML = '<div class="list-state"><p>正在加载投稿…</p></div>';
  try {
    const data = await api(`/api/admin/submissions?review_status=${requestedStatus}`);
    if (requestId !== listRequest) return;
    state.items = data.items || [];
    for (const status of ['pending','approved','rejected']) $(`#count-${status}`).textContent = data.counts?.[status] || 0;
    state.selected = keepSelection && state.items.some(item => item.id === state.selected) ? state.selected : state.items[0]?.id || null;
    renderList();
    if (state.selected) renderDetail();
  } catch (error) {
    if (requestId !== listRequest) return;
    if (error.status === 401) return showLogin();
    $('#submission-list').innerHTML = '<div class="list-state"><p>投稿加载失败，请重试</p></div>';
    $('#review-error').textContent = error.message;
  }
}

$('#login-form').addEventListener('submit', async event => {
  event.preventDefault();
  const button = $('#login-form button');
  button.disabled = true;
  $('#login-error').textContent = '';
  try {
    await api('/api/admin/login', {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({key:$('#admin-key').value})});
    $('#admin-key').value = '';
    showReview();
  } catch (error) { $('#login-error').textContent = error.message; }
  finally { button.disabled = false; }
});

$('#logout-button').addEventListener('click', async () => {
  try { await api('/api/admin/logout', {method:'POST'}); showLogin(); }
  catch (error) { $('#review-error').textContent = error.message; }
});

$('#refresh-button').addEventListener('click', () => loadSubmissions(true));

document.addEventListener('click', async event => {
  const tab = event.target.closest('[data-review-status]');
  if (tab) {
    state.status = tab.dataset.reviewStatus;
    $$('[data-review-status]').forEach(button => {
      const active = button === tab;
      button.classList.toggle('active', active);
      button.setAttribute('aria-selected', active);
    });
    return loadSubmissions();
  }
  const row = event.target.closest('[data-submission-id]');
  if (row) {
    state.selected = row.dataset.submissionId;
    $$('.review-list-item').forEach(button => button.classList.toggle('active', button === row));
    renderDetail();
    return;
  }
  const decision = event.target.closest('[data-decision]');
  if (!decision || !state.selected) return;
  const note = $('#review-note').value.trim();
  if (decision.dataset.decision === 'rejected' && note.length < 5) {
    $('#decision-error').textContent = '驳回时请填写至少 5 字的原因';
    $('#review-note').focus();
    return;
  }
  $$('.decision-button').forEach(button => button.disabled = true);
  $('#decision-error').textContent = '';
  try {
    await api(`/api/admin/submissions/${encodeURIComponent(state.selected)}/review`, {
      method:'POST', headers:{'Content-Type':'application/json'},
      body:JSON.stringify({decision:decision.dataset.decision, note}),
    });
    await loadSubmissions();
  } catch (error) {
    if (error.status === 401) return showLogin();
    $('#decision-error').textContent = error.message;
    $$('.decision-button').forEach(button => button.disabled = false);
  }
});

icons();
api('/api/admin/me').then(showReview).catch(showLogin);
