const views = {
  servers: ['01 / 03', 'Shared tools.', 'A server has one definition. Pick which accounts use it, and review outside edits before replacing them.', 'Ornetic’s MCP Servers page shows four shared servers beside the account sidebar'],
  account: ['02 / 03', 'Separate logins.', 'Open a specific account and see exactly which skills, agents, commands, settings, and instructions it shares.', 'An example Claude account with a separate login and switches for each part of the shared setup'],
  plugins: ['03 / 03', 'Plugin reviews.', 'Follow a Claude list from a supported Codex account. Review a marketplace or plugin before making a change.', 'The Codex Plugins page shows marketplace reviews, available actions, and disabled automatic switches']
};
const switches = document.querySelector('.switch');
function show(key) {
  const [count, title, copy, alt] = views[key];
  const src = 'assets/' + key + '.webp';
  document.querySelector('#count').textContent = count;
  document.querySelector('#view-title').textContent = title;
  document.querySelector('#view-copy').textContent = copy;
  const image = document.querySelector('#screen');
  image.src = src;
  image.alt = alt;
  const link = document.querySelector('#enlarge');
  link.href = src;
  link.setAttribute('aria-label', 'Open full-size screenshot: ' + title);
  document.querySelector('#full').href = src;
  for (const button of switches.querySelectorAll('button')) button.setAttribute('aria-pressed', String(key === button.dataset.pane));
}
switches.addEventListener('click', event => {
  const button = event.target.closest('button[data-pane]');
  if (button) show(button.dataset.pane);
});
switches.hidden = false;
