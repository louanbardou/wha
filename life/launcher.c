/* Tiny launcher so that Full Disk Access can be given to this app only, not to every Python script.
   It runs one fixed script and passes no argument through. */
#include <pwd.h>
#include <spawn.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
int main(void) {
    char script[1024], home_var[1100];
    struct passwd *user = getpwuid(getuid()); /* never from the environment */
    if (!user) return 1;
    const char *home = user->pw_dir;
    snprintf(home_var, sizeof home_var, "HOME=%s", home);
    /* a fixed environment: nothing is inherited from whoever starts the app */
    char *environment[] = {home_var, "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8", NULL};
    snprintf(script, sizeof script, "%s/Library/Application Support/WhaLife/app/export.py", home);
    char *args[] = {"/Applications/Xcode.app/Contents/Developer/usr/bin/python3", "-I", "-B", "-c",
                    "import sys,runpy;p=sys.argv[1];sys.path.insert(0,p.rsplit('/',1)[0]);sys.argv=[p];runpy.run_path(p,run_name='__main__')",
                    script, NULL};
    pid_t child;
    int status = 1;
    if (posix_spawn(&child, args[0], NULL, NULL, args, environment) != 0) return 1;
    waitpid(child, &status, 0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
