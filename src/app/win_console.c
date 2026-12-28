/* win_console.c - duet-gui.exe and the console Windows opens for it.
 *
 * It is a console program, so that `duet-gui --help` and `--render` print in a
 * command window, and a script waits for them. Started by a double click it gets
 * a console of its own, a black window beside DUET's. Whose console it is, the
 * number of programs in it says: one, and it is ours.
 */
#include <windows.h>
#include <conio.h>
#include <io.h>
#include <stdio.h>
#include <stdlib.h>

static int g_ours = 0;

/* DUET ends and never had a window: what it said is in a console that goes with
 * it. A minute at most, nobody may be looking. */
static void stay(void)
{
    int i;

    if (!g_ours)
        return;
    fputs("\n(any key closes this window, or it goes in a minute)\n", stderr);
    for (i = 0; i < 1200 && !_kbhit(); i++)
        Sleep(50);
}

/* DUET is about to open its window: is there a console that only it uses? */
void sm_console_find(void)
{
    DWORD who[2];

    if (g_ours || GetConsoleProcessList(who, 2) != 1)
        return;
    g_ours = 1;
    atexit(stay);
}

/* The window is there: that console goes. What is printed from here on goes
 * nowhere, and not into a file that got the old handle's number. */
void sm_console_close(void)
{
    if (!g_ours)
        return;
    g_ours = 0;
    if (freopen("NUL", "r", stdin))
        SetStdHandle(STD_INPUT_HANDLE, (HANDLE)_get_osfhandle(_fileno(stdin)));
    if (freopen("NUL", "w", stdout))
        SetStdHandle(STD_OUTPUT_HANDLE, (HANDLE)_get_osfhandle(_fileno(stdout)));
    if (freopen("NUL", "w", stderr))
        SetStdHandle(STD_ERROR_HANDLE, (HANDLE)_get_osfhandle(_fileno(stderr)));
    FreeConsole();
}
