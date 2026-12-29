# Calculator

Open Menu > Apps > Calculator, type an expression and press Enter.
For example, `12.5*(3+4)/2` gives 43.75.

## What you can type

- Operators: `+ - * / ^ %` and parentheses. `%` is the remainder
  (modulo), not percent.
- Constants: `pi` and `e`.
- Functions, always with parentheses:
  `sqrt abs round floor ceil sin cos tan log ln`. `log` is base 10
  and `ln` is the natural logarithm. `round` rounds a half away from
  zero.
- `ans`: the last result. It starts at 0.
- Numbers such as `1e-3`.

Multiplication must be written out: `2*pi`, not `2pi`. Powers group
from the right, so `2^3^2` is 512. A power comes before a minus sign,
so `-2^2` is -4.

Trigonometry uses radians unless you switch to degrees in the actions
menu. The display shows RAD or DEG in the top left.

## Precision

Results show up to 12 digits, and very large or small values use
scientific notation. The arithmetic itself is accurate to about 7
digits, so do not rely on the digits after that.

## Screen

The display shows your entry, or the last result, in large digits on
the right. Above it in small text is the expression that produced the
result, or the error message. With Settings > Display > Text size set
to Large or Extra large, the digits and key labels switch to a bigger
font.

Below the display is a 4x5 keypad:

```
C  (  )  /
7  8  9  *
4  5  6  -
1  2  3  +
0  .  <- =
```

Touch a key, or move with the trackball and press Enter. `C` clears
the entry and the result, `<-` deletes one character and `=`
evaluates. Typing on the keyboard selects `=` again, so Enter after
typing evaluates the expression. An operator typed straight after a
result continues from it: `84` then `+2` evaluates `ans+2`.

## Keyboard

Number keys type numbers without Alt: the calculator swaps the keyboard
layers, so W is 1, Z is 7, O is + and so on. Hold Alt to type a letter
(for sqrt, sin, pi, ans).

Alt+Up/Down recalls earlier expressions; Down past the newest restores
your draft.

## Actions menu

Alt+M lists:

- Insert ^ and Insert % for power and modulo.
- Insert ans for the last result.
- Use degrees / Use radians switches the trigonometry mode. In degrees,
  whole quarter turns are exact: `sin(180)` is 0.
- History lists the expressions from this session; pick one to edit
  it again.

## Limits

Backspace deletes one character. On an empty input, Back (the
back-arrow key) leaves the Calculator. An error keeps the expression
so you can correct it, and leaves `ans` unchanged.

The last 50 expressions are kept until you close the Calculator. An
expression can be 256 characters long and nest 32 levels deep. Nothing
is saved or sent over the mesh.
