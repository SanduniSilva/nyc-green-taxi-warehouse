const controls = document.querySelector('.chart-controls');
const buttons = Array.from(controls.querySelectorAll('button'));

function showMeasure(selected) {
  for (const button of buttons) {
    const isSelected = selected === button;
    button.setAttribute('aria-pressed', String(isSelected));
    document.getElementById(button.getAttribute('aria-controls')).hidden = !isSelected;
  }
}

for (const button of buttons) {
  button.addEventListener('click', () => showMeasure(button));
}

showMeasure(buttons[0]);
controls.hidden = false;
