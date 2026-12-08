#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

int main(void) {
    /* 1. Baked config file path via access(), stat(), and fopen() */
    int acc = access(BAKED_CONF, R_OK);
    struct stat st;
    int st_rc = stat(BAKED_CONF, &st);
    printf("access(%s)=%d stat=%d\n", BAKED_CONF, acc, st_rc);

    FILE *fp = fopen(BAKED_CONF, "r");
    if (fp) {
        char line[128] = "";
        fgets(line, sizeof(line), fp);
        fclose(fp);
        printf("config_contents=%s", line);
    } else {
        printf("config_contents=FAILED\n");
    }

    /* 2. Baked plugin path via dlopen() */
    void *h = dlopen(BAKED_PLUGIN, RTLD_NOW);
    if (h) {
        const char *(*fn)(void) = dlsym(h, "plugin_tag");
        printf("dlopen_result=%s\n", fn ? fn() : "no-sym");
        dlclose(h);
    } else {
        printf("dlopen_result=FAILED (%s)\n", dlerror());
    }

    /* 3. Baked helper executable path via execv() */
    pid_t pid = fork();
    if (pid == 0) {
        char *args[] = { (char *)BAKED_HELPER, NULL };
        execv(BAKED_HELPER, args);
        printf("execv_result=FAILED\n");
        _exit(127);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    printf("child_exit=%d\n", WIFEXITED(status) ? WEXITSTATUS(status) : -1);
    return 0;
}
