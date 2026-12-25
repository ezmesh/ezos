# Calculator

Open Apps > Calculator. Type an expression and press Enter, for example
`12.5*(3+4)/2`. The result shows up to 12 significant digits; very large
or small values use scientific notation. `ans` holds the last successful
result (initially 0) without display rounding. Arithmetic uses the
firmware's 32-bit Lua floats (about 7 reliable decimal digits); displaying
12 digits does not increase that precision.

Use `+ - * / ^ %` and parentheses. `%` is modulo, not percent.
Powers associate right to left: `2^3^2` is 512. Powers bind more tightly
than unary minus: `-2^2` is -4. Decimal scientific input such as `1e-3`
is accepted. Multiplication must be explicit (`2*pi`, not `2pi`).

Constants: `pi`, `e`. Functions require parentheses:
`sqrt abs round floor ceil sin cos tan log ln`.
Trigonometry uses radians by default; the mode (RAD or DEG) shows in
the top left of the display. `log` is base 10; `ln` is natural
logarithm. `round` rounds ties away from zero.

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

## Actions menu (Alt+M)

- Insert ^ and Insert % for power and modulo.
- Insert ans for the last result.
- Use degrees / Use radians switches the trigonometry mode. In degrees,
  whole quarter turns are exact: `sin(180)` is 0.
- History lists the expressions from this session; pick one to edit
  it again.

Backspace deletes one character; on an empty input it exits. Errors keep
the expression for correction and leave `ans` unchanged. The last 50
successful expressions stay in memory until you close the calculator.
Input is limited to 256 characters and 32 nested operations. Nothing is
saved to flash or sent over the mesh.
