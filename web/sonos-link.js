'use strict';
const $ = id => document.getElementById(id);
const code = new URL(location.href).searchParams.get('code');
let csrf = '';
$('server').textContent = location.hostname;
async function api(path, data) {
  const response = await fetch(path, {method: data ? 'POST' : 'GET', credentials: 'same-origin',
    headers: data ? {'Content-Type': 'application/json', 'X-CSRF-Token': csrf} : {},
    ...(data ? {body: JSON.stringify(data)} : {})});
  const result = await response.json();
  if (!response.ok) throw new Error(result.error || 'Please try again.');
  return result;
}
async function load() {
  try {
    const me = await api('/api/v1/me');
    csrf = me.csrf;
    $('account').textContent = me.display_name || me.username;
    $('login').hidden = true; $('consent').hidden = false;
  } catch (_) { $('login').hidden = false; $('consent').hidden = true; }
}
$('login').addEventListener('submit', async event => {
  event.preventDefault(); $('status').textContent = '';
  const button = $('login').querySelector('button'); button.disabled = true;
  const data = new FormData($('login'));
  try {
    await api('/api/v1/auth/login', {username: data.get('username'), password: data.get('password')});
    $('login').reset(); await load();
  } catch (error) { $('status').textContent = error.message; }
  finally { button.disabled = false; }
});
$('connect').addEventListener('click', async () => {
  $('status').textContent = ''; $('connect').disabled = true;
  try { await api('/api/v1/sonos/authorize', {code}); $('consent').hidden = true; $('done').hidden = false; }
  catch (error) { $('status').textContent = error.message; $('connect').disabled = false; }
});
load();
