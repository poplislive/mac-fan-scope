// Mac Fan Scope: finite-duration, increase-only native fan controller prototype.
// Hardware write path is not enabled in the ordinary development build.
#include "../Sources/FanRead.h"
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <unistd.h>
#include <math.h>
#include <limits.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/sysctl.h>
#include <time.h>
#include <IOKit/IOKitLib.h>

typedef struct { double mode, target, rpm, min, max, hottest; } Reading;
typedef struct {
    bool (*sample)(Reading *);
    bool (*set_mode)(bool);
    bool (*set_target)(double);
} Device;
typedef struct { bool curve; double value, full; } Plan;
static bool automated(double v) { return v == 0 || v == 3; }
static bool usable(Reading r) {
    return isfinite(r.rpm) && isfinite(r.target) && isfinite(r.min) && isfinite(r.max)
        && r.min >= 500 && r.max <= 7000 && r.max > r.min && r.rpm >= 0 && r.rpm <= r.max + 250
        && r.target >= r.min && r.target <= r.max;
}
// The attended prototype trial only runs on a cool Mac; the shipped helper uses Swift policy instead.
static bool cool(Reading r) { return r.hottest > 0 && r.hottest < 85; }
static bool planned_target(Plan p, Reading r, double floor, double *value) {
    if (!usable(r) || !cool(r) || !isfinite(floor) || floor < r.min || floor > r.max || !isfinite(p.value))
        return false;
    double wanted = p.value;
    if (p.curve) {
        if (!isfinite(p.full) || p.value < 30 || p.value > 70 || p.full < 75 || p.full > 85) return false;
        double t = fmax(0, fmin(1, (r.hottest - p.value) / (p.full - p.value)));
        wanted = r.min + t * (r.max - r.min);
    } else if (wanted < floor || wanted > r.max) return false;
    *value = ceil(fmax(floor, wanted));
    return *value <= r.max;
}
static void delay_ms(long n) { struct timespec t = {n / 1000, (n % 1000) * 1000000}; nanosleep(&t, NULL); }
static bool wait_mode(Device d, bool manual) {
    for (int i = 0; i < 15; ++i) {
        Reading r;
        if (d.sample(&r) && (manual ? r.mode == 1 : automated(r.mode))) return true;
        delay_ms(100);
    }
    return false;
}
static bool restore(Device d) {
    for (int i = 0; i < 3; ++i) {
        (void)d.set_mode(false);
        if (wait_mode(d, false)) return true;
    }
    return false;
}
static bool command(Device d, double rpm) {
    if (!d.set_target(rpm)) return false;
    for (int i = 0; i < 15; ++i) {
        Reading r;
        if (d.sample(&r) && usable(r) && r.mode == 1 && fabs(r.target - rpm) <= 2) return true;
        delay_ms(100);
    }
    return false;
}
static bool begin(Device d, Plan p, double *floor, double *target) {
    Reading first;
    if (!d.sample(&first) || !automated(first.mode) || !usable(first) || !cool(first)) return false;
    *floor = ceil(fmax(first.target, first.rpm));
    return planned_target(p, first, *floor, target);
}
// A firmware target echo is not a measured response. Require two consecutive
// fresh measurements and a real increase over the preflight speed.
static bool rose_to_target(Reading r, double baseline, double requested) {
    return usable(r) && cool(r) && r.mode == 1 && isfinite(baseline)
        && requested >= baseline + 200 && fabs(r.target - requested) <= 2
        && fabs(r.rpm - requested) <= 100 && r.rpm >= baseline + 100;
}
static unsigned proof_count(unsigned previous, Reading r, double baseline, double target) {
    return rose_to_target(r, baseline, target) ? previous + 1 : 0;
}
static bool enter(Device d, double target) {
    return d.set_mode(true) && wait_mode(d, true) && command(d, target);
}

static bool real_sample(Reading *r) {
    if (!(readTelemetry("F0Md", &r->mode) && readTelemetry("F0Tg", &r->target)
        && readTelemetry("F0Ac", &r->rpm) && readTelemetry("F0Mn", &r->min)
        && readTelemetry("F0Mx", &r->max))) return false;
    const char *const sensors[] = {"Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y"};
    r->hottest = NAN;
    double peak = 0;
    for (size_t i=0; i<sizeof sensors/sizeof *sensors; ++i) {
        double t;
        if (!readTelemetry(sensors[i], &t) || t <= 0 || t > 130) return true;
        if (t > peak) peak = t;
    }
    r->hottest = peak;
    return true;
}

#if defined(FANSCOPE_ENABLE_ATTENDED_HARDWARE)
typedef struct {
    uint32_t key; uint8_t reserved0[24]; uint32_t size, type;
    uint8_t attr, reserved1[3], result, status, operation, reserved2;
    uint32_t index; uint8_t data[32];
} SMCMessage;
_Static_assert(sizeof(SMCMessage)==80 && __builtin_offsetof(SMCMessage, data)==48, "SMC ABI");
#define FOUR(a,b,c,d) (((uint32_t)(a)<<24)|((uint32_t)(b)<<16)|((uint32_t)(c)<<8)|(uint32_t)(d))
static bool call(io_connect_t c, SMCMessage *in, SMCMessage *out) {
    size_t n=sizeof *out;
    memset(out,0,sizeof *out);
    return IOConnectCallStructMethod(c, 2, in, sizeof *in, out, &n)==KERN_SUCCESS &&
        n==sizeof *out && out->result==0;
}
static bool write_fan(bool mode, double value) {
    if (!isfinite(value) || (mode ? (value != 0 && value != 1) : (value < 500 || value > 7000))) return false;
    io_service_t service=IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return false;
    io_connect_t connection=IO_OBJECT_NULL;
    kern_return_t opened=IOServiceOpen(service,mach_task_self(),0,&connection);
    IOObjectRelease(service);
    if (opened != KERN_SUCCESS) return false;
    SMCMessage in={.key=mode ? FOUR('F','0','M','d') : FOUR('F','0','T','g'), .operation=9}, out;
    bool ok=call(connection,&in,&out);
    if (ok && mode && out.size==1 && out.type==FOUR('u','i','8',' ')) {
        in.size=1; in.data[0]=(uint8_t)value;
    } else if (ok && !mode && out.size==4 && out.type==FOUR('f','l','t',' ')) {
        float f=(float)value;
        in.size=4; memcpy(in.data,&f,4);
    } else ok=false;
    in.operation=6;
    if (ok) ok=call(connection,&in,&out);
    IOServiceClose(connection);
    return ok;
}
static bool real_mode(bool m) { return write_fan(true,m ? 1 : 0); }
static bool real_target(double t) { return write_fan(false,t); }
static volatile sig_atomic_t cancelled;
static void cancel(int n) { (void)n; cancelled=1; }
static bool elapsed(struct timespec start, double limit) {
    struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
    return (now.tv_sec-start.tv_sec) + (now.tv_nsec-start.tv_nsec)/1e9 >= limit;
}
static int run_attended(Device d, Plan p, unsigned seconds) {
    char model[32]={0}; size_t n=sizeof model;
    if (geteuid()!=0 || !isatty(STDIN_FILENO)
        || sysctlbyname("hw.model",model,&n,NULL,0)!=0 || strcmp(model,"Mac16,10")) {
        fputs("Refused: attended administrator session on base M4 Mini required.\n",stderr);
        return 3;
    }
    // The prototype never takes over an existing manual session.
    double floor, target;
    if (!begin(d,p,&floor,&target) || target < floor+200 || target > floor+350) {
        fputs("Refused: not in Auto, not cool enough, or initial increase outside 200–350 RPM.\n",stderr);
        return 4;
    }
    if (fputs("Type APPLY to start a short fan test: ",stdout)<0 || fflush(stdout)) return 4;
    char confirm[16]; if (!fgets(confirm,sizeof confirm,stdin) || strcmp(confirm,"APPLY\n")) return 4;
    if (!begin(d,p,&floor,&target) || target < floor+200 || target > floor+350) return 4;

    // Reset only a session this process armed. Child watches EOF if parent dies.
    int channel[2]; if (pipe(channel)) return 4;
    pid_t watcher=fork();
    if (watcher<0) { close(channel[0]); close(channel[1]); return 4; }
    if (watcher==0) {
        close(channel[1]); signal(SIGINT,SIG_IGN); signal(SIGHUP,SIG_IGN);
        char b; ssize_t r=read(channel[0],&b,1); close(channel[0]);
        if (r==1 && b=='A') _exit(0);
        _exit(restore(d) ? 0 : 6);
    }
    close(channel[0]);
    signal(SIGPIPE,SIG_IGN);
    signal(SIGINT,cancel); signal(SIGTERM,cancel); signal(SIGHUP,cancel);
    bool ok=!cancelled && enter(d,target);
    struct timespec start; clock_gettime(CLOCK_MONOTONIC,&start);
    double observed_target = target;
    unsigned proof = 0;
    bool measured = false;
    while (ok && !cancelled && !elapsed(start,seconds)) {
        Reading r;
        double next;
        if (!d.sample(&r) || r.mode!=1 || !planned_target(p,r,floor,&next) || next>floor+350) {
            ok=false; break;
        }
        if (fabs(next - observed_target) > 2) {
            if (!command(d,next)) { ok=false; break; }
            observed_target = next;
            proof = 0;
        } else {
            proof = proof_count(proof, r, floor, observed_target);
            if (proof >= 2) measured = true;
        }
        printf("requested %.0f RPM; measured %.0f RPM; hottest %.1f C\n",next,r.rpm,r.hottest);
        delay_ms(500);
    }
    bool reset=restore(d);
    if (reset) (void)write(channel[1],"A",1);
    close(channel[1]);
    int status=0; pid_t done=waitpid(watcher,&status,0);
    if (!reset || done<0 || !WIFEXITED(status) || WEXITSTATUS(status)!=0) {
        fputs("Auto restoration was not verified after the trial. Check the fan in the prior app.\n",stderr);
        return 6;
    }
    puts("Firmware readback: automatic.");
    if (!ok || cancelled || !measured) {
        fputs("Trial did not verify stable physical response. A target echo alone is not a pass.\n", stderr);
        return 5;
    }
    puts("Measured response verified.");
    return 0;
}
#endif

static Reading fixture;
static bool fail_write, pretend_target, fail_restore;
static bool read_fixture(Reading *r) { *r=fixture; return true; }
static bool mode_fixture(bool manual) {
    if (!manual && fail_restore) return false;
    fixture.mode=manual ? 1 : 0; return true;
}
static bool target_fixture(double rpm) {
    if (fail_write) return false;
    if (!pretend_target) fixture.target=rpm;
    return true;
}
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"Failed check at line %d: %s\n",__LINE__,#x); return 1; } ++count; } while(0)
static int self_test(void) {
    int count=0;
    Device d={read_fixture, mode_fixture,target_fixture};
    fixture=(Reading){0, 2000, 2100, 1000, 4900, 60};
    double floor, target;
    CHECK(begin(d,(Plan){false,2350,0},&floor,&target) && floor==2100 && target==2350);
    CHECK(!begin(d,(Plan){false,1800,0},&floor,&target));
    CHECK(begin(d,(Plan){true,50,85},&floor,&target) && target==2115);
    fixture.mode=1;
    CHECK(!begin(d,(Plan){false,2300,0},&floor,&target));
    fixture.mode=0;
    fixture.hottest=NAN;
    CHECK(!begin(d,(Plan){false,2300,0},&floor,&target));
    fixture.hottest=85;
    CHECK(!begin(d,(Plan){false,2300,0},&floor,&target));
    fixture.hottest=60;
    CHECK(enter(d,2350) && fixture.mode==1 && fixture.target==2350);
    CHECK(proof_count(0,fixture,2100,2350)==0); // Echo only.
    fixture.rpm=2355;
    CHECK(proof_count(0,fixture,2100,2350)==1);
    CHECK(proof_count(1,fixture,2100,2350)==2);
    fixture.rpm=2200;
    CHECK(proof_count(1,fixture,2100,2350)==0); // Nonconsecutive.
    fixture.rpm=2350; fixture.hottest=NAN;
    CHECK(proof_count(1,fixture,2100,2350)==0);
    fixture.hottest=60; fixture.mode=0;
    CHECK(proof_count(1,fixture,2100,2350)==0);
    fixture.mode=1; fixture.rpm=2100;
    CHECK(restore(d) && fixture.mode==0);
    fail_write=true;
    CHECK(!enter(d,2450) && restore(d));
    fail_write=false; pretend_target=true;
    CHECK(!enter(d,2450) && restore(d));
    pretend_target=false;
    fixture.mode=1; fail_restore=true;
    CHECK(!restore(d));
    printf("%d controller checks passed (simulated fan; no hardware writes).\n",count);
    return 0;
}
int main(int argc, char **argv) {
    if (argc==2 && !strcmp(argv[1],"--self-test")) return self_test();
    if (argc==2 && !strcmp(argv[1],"--preflight")) {
        Reading r;
        char model[32]={0}; size_t n=sizeof model;
        if (sysctlbyname("hw.model",model,&n,NULL,0)!=0 || strcmp(model,"Mac16,10")) {
            puts("Blocked: this controller is scoped to the base M4 Mac mini.");
            return 3;
        }
        if (!real_sample(&r)) {
            puts("Blocked: firmware telemetry could not be read.");
            return 4;
        }
        if (!automated(r.mode)) {
            puts("Blocked: firmware is not in Automatic. No override was attempted.");
            return 4;
        }
        if (!usable(r) || !cool(r)) {
            puts("Blocked: fan or temperature telemetry is outside the trial limits.");
            return 4;
        }
        double floor=ceil(fmax(r.target,r.rpm));
        if (floor+200>r.max) {
            puts("Blocked: no room for a conservative increase.");
            return 4;
        }
        printf("Read-only preflight passed: automatic at %.0f measured RPM; trial target %.0f RPM.\n",r.rpm,fmin(r.max,floor+250));
        puts("Preflight does not grant administrator access or change the fan.");
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--status")) {
        Reading r;
        if (!real_sample(&r)) { puts("Hardware status unavailable."); return 2; }
        printf("mode=%s measured=%.0f target=%.0f range=%.0f..%.0f hottest=%.2f\n",
            automated(r.mode) ? "automatic" : (r.mode==1 ? "manual" : "unknown"),
            r.rpm,r.target,r.min,r.max,r.hottest);
        return 0;
    }
#if defined(FANSCOPE_ENABLE_ATTENDED_HARDWARE)
    if (argc==3 && !strcmp(argv[1],"--fixed")) {
        char *end; double rpm=strtod(argv[2],&end);
        if (end==argv[2] || *end || !isfinite(rpm)) return 2;
        return run_attended((Device){real_sample,real_mode,real_target}, (Plan){false,rpm,0}, 8);
    }
    if (argc==4 && !strcmp(argv[1],"--curve")) {
        char *a,*b; double low=strtod(argv[2],&a), high=strtod(argv[3],&b);
        if (a==argv[2] || b==argv[3] || *a || *b) return 2;
        return run_attended((Device){real_sample,real_mode,real_target}, (Plan){true,low,high}, 8);
    }
#endif
    fputs("Use --status, --preflight or --self-test. Live writes are not enabled in the user build.\n",stderr);
    return 2;
}
