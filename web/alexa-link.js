'use strict';
(() => {
  const $ = selector => document.querySelector(selector);
  const query = new URLSearchParams(location.search);
  const args = Object.fromEntries(query);
  let me = null;
  let config = null;
  const error = message => { $('#error').textContent = message; $('#error').hidden = false; };
  async function api(path, data, csrf) {
    const headers = { Accept: 'application/json' };
    if (data) headers['Content-Type'] = 'application/json';
    if (csrf) headers['X-CSRF-Token'] = csrf;
    const response = await fetch(path, { method: data ? 'POST' : 'GET', credentials: 'same-origin',
      headers, ...(data ? { body: JSON.stringify(data) } : {}) });
    const body = await response.json();
    if (!response.ok) throw Error(typeof body.error === 'string' ? body.error : 'Please try again.');
    return body;
  }
  function origin(value) {
    const url = new URL(value);
    if (url.protocol !== 'https:' || (url.port && url.port !== '443') || url.username || url.password ||
        !['', '/'].includes(url.pathname) || url.search || url.hash || !url.hostname.includes('.') ||
        /^[0-9.]+$/.test(url.hostname) || /[\[\]:]/.test(url.hostname)) {
      throw Error('Use your server’s public HTTPS address, without a path or credentials.');
    }
    return url.origin;
  }
  async function signedIn() {
    try {
      me = await api('/api/v1/me');
      $('#login-form').hidden = true;
      $('#account-name').textContent = me.display_name || me.username;
      $('#server-name').textContent = location.hostname;
      $('#consent').hidden = false;
    } catch (_) {
      $('#login-form').hidden = false;
      $('#login-server').textContent = location.hostname;
    }
  }
  async function busy(form, work) {
    $('#error').hidden = true;
    const button = form.querySelector('button');
    button.disabled = true;
    try { await work(); } catch (failure) { error(failure.message || 'Please try again.'); }
    finally { button.disabled = false; }
  }
  $('#server-form').onsubmit = event => {
    event.preventDefault();
    busy(event.currentTarget, async () => {
      const server = origin($('#server').value.trim());
      const selected = await api('/api/v1/alexa/server', { server, authorization: args });
      if (origin(selected.origin) !== server) throw Error('The server address could not be verified.');
      location.assign(server + '/alexa/authorize?' + query.toString());
    });
  };
  $('#login-form').onsubmit = event => {
    event.preventDefault();
    busy(event.currentTarget, async () => {
      await api('/api/v1/auth/login', { username: $('#username').value, password: $('#password').value });
      $('#password').value = '';
      await signedIn();
    });
  };
  $('#allow').onclick = () => busy($('#consent'), async () => {
    const result = await api('/api/v1/alexa/authorize', args, me.csrf);
    const target = new URL(result.redirect);
    if (!config.redirect_uris.includes(target.origin + target.pathname)) throw Error('Invalid account-linking redirect.');
    location.assign(target.href);
  });
  $('#deny').onclick = () => {
    const target = new URL(args.redirect_uri);
    if (!config.redirect_uris.includes(target.href)) return error('Invalid account-linking redirect.');
    target.searchParams.set('error', 'access_denied'); target.searchParams.set('state', args.state);
    location.assign(target.href);
  };
  (async () => {
    config = await api('/api/v1/alexa/config');
    if (!config.redirect_uris.includes(args.redirect_uri)) throw Error('Invalid account-linking request.');
    if (location.pathname === '/alexa/link') $('#server-form').hidden = false;
    else await signedIn();
  })().catch(failure => error(failure.message));
})();
