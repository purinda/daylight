'use strict';

// Developer-only illustration. No performance test runs on this computer.
function debugStats(container) {
  const samples = [11,11.7,11.2,12.3,12,12.7,11.7,12.5,13.4,14.1,13.2,11.9,12.2,11.1,12.7,16.4,17.3,13.9,12.3,12.1,11.3,11.8,13.8,12.4,11.7,12.3,12.8,11.4,10.9,12.4,11.8,12.8,13.4,13,14.7,18.2,15,14.3,12.4,12.9,12.3,12.1,11.7,12.7,11.1,11.3,10.6,11.9,12.3,12.8,11.6,13.2,14.5,13.6,12.8,13.4,12.7,12,12.4,12.2,12.8];
  const ordered = [...samples].sort((a,b) => a-b);
  const p95 = ordered[Math.ceil(ordered.length * .95) - 1];
  const mid = ordered[Math.floor(ordered.length / 2)];
  const points = samples.map((v,i) => [i * 4.8, 67 - (v - 9) * 6]).join(' ');
  container.classList.add('debug');
  container.insertAdjacentHTML('beforeend', `<h3>Client video delay</h3>
    <div class="spread"><div class="delay">${mid.toFixed(1)} ms</div><small>${p95.toFixed(1)} ms p95</small></div>
    <svg class="trace" aria-label="Sample video delay over 30 seconds" viewBox="0 0 288 74">
      <path d="M0 20H288M0 45H288M0 70H288" opacity=".2" stroke-dasharray="3 3"/>
      <polyline points="${points}"/></svg>
    <h3>On this Mac</h3>${[['Decode queue','0.7 ms'],['Decode','3.1 ms'],['Render queue','1.4 ms'],
      ['Presentation','7.2 ms'],['Frame gap · p95','16.9 ms'],['Frames dropped','0'],['RTT deviation','0.6 ms']].map(
        ([label,value]) => `<div class="spread"><span>${label}</span><b>${value}</b></div>`).join('')}
    ${button('Run Benchmark','benchmark','primary')}`);
}
actions.benchmark = () => modal('Run Benchmark',
  '<p>Preview a 30-second warm-up and a two-minute run with sample data.</p>',
  button('Cancel','cancel','btn') + button('Preview Result','result','primary'));
actions.result = () => modal('Sample result','<p>60 fps · 0 dropped frames</p><p>Illustrative data only. No benchmark ran.</p>',button('Done','cancel','primary'));
