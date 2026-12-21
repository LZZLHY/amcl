/* SDL2 对外提供设备下标和稳定实例号。只有 AMCL_ReadJoystickList 的发布段调用 AddJoystickID。 */
#ifdef _WIN32
static SRWLOCK amcl_cache_mutex = SRWLOCK_INIT;
static CONDITION_VARIABLE amcl_cache_idle = CONDITION_VARIABLE_INIT;
#define AMCL_CACHE_LOCK() AcquireSRWLockExclusive(&amcl_cache_mutex)
#define AMCL_CACHE_UNLOCK() ReleaseSRWLockExclusive(&amcl_cache_mutex)
#define AMCL_CACHE_WAIT() SleepConditionVariableSRW(&amcl_cache_idle, &amcl_cache_mutex, INFINITE, 0)
#define AMCL_CACHE_WAKE() WakeAllConditionVariable(&amcl_cache_idle)
#else
static pthread_mutex_t amcl_cache_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t amcl_cache_idle = PTHREAD_COND_INITIALIZER;
#define AMCL_CACHE_LOCK() pthread_mutex_lock(&amcl_cache_mutex)
#define AMCL_CACHE_UNLOCK() pthread_mutex_unlock(&amcl_cache_mutex)
#define AMCL_CACHE_WAIT() pthread_cond_wait(&amcl_cache_idle, &amcl_cache_mutex)
#define AMCL_CACHE_WAKE() pthread_cond_broadcast(&amcl_cache_idle)
#endif

static Uint64 amcl_requested, amcl_published;
static unsigned amcl_enumerating;
static bool amcl_cache_open = true;

static void AMCL_ResumeJoystickCache(void)
{
    AMCL_CACHE_LOCK();
    amcl_cache_open = true;
    AMCL_CACHE_UNLOCK();
}

static void AMCL_ResetJoystickCache(void)
{
    SDL_JoystickID *devices, *instances;
    AMCL_CACHE_LOCK();
    amcl_cache_open = false;
    while (amcl_enumerating) {
        AMCL_CACHE_WAIT();
    }
    devices = joystick_list;
    instances = joystick_instance_list;
    joystick_list = joystick_instance_list = NULL;
    num_joysticks = num_joystick_instances = 0;
    AMCL_CACHE_UNLOCK();
    SDL3_free(devices);
    SDL3_free(instances);
}

static SDL_JoystickID JoystickID2to3(SDL2_JoystickID id)
{
    SDL_JoystickID result = 0;
    AMCL_CACHE_LOCK();
    if (id >= 0 && id < num_joystick_instances) result = joystick_instance_list[id];
    AMCL_CACHE_UNLOCK();
    return result;
}

static SDL2_JoystickID JoystickID3to2(SDL_JoystickID id)
{
    SDL2_JoystickID result = -1;
    AMCL_CACHE_LOCK();
    for (int i = 0; i < num_joystick_instances; ++i) {
        if (joystick_instance_list[i] == id) { result = i; break; }
    }
    AMCL_CACHE_UNLOCK();
    return result;
}

static SDL_JoystickID AMCL_JoystickAt(int idx, bool report_error)
{
    AMCL_CACHE_LOCK();
    const int count = num_joysticks;
    const bool valid = idx >= 0 && idx < count;
    const SDL_JoystickID id = valid ? joystick_list[idx] : 0;
    AMCL_CACHE_UNLOCK();
    if (!valid && report_error) SDL3_SetError("There are %d joysticks available", count);
    return id;
}

static SDL_JoystickID GetJoystickInstanceFromIndex(int idx)
{
    return AMCL_JoystickAt(idx, true);
}

static int AMCL_ReadJoystickList(void)
{
    int count = 0;
    if (!AMCL_CurrentProcess()) return -1;
    AMCL_CACHE_LOCK();
    if (!amcl_cache_open) {
        AMCL_CACHE_UNLOCK();
        return 0;
    }
    const Uint64 request = ++amcl_requested;
    ++amcl_enumerating;
    AMCL_CACHE_UNLOCK();

    /* SDL 的设备锁也可能在事件回调中由调用者持有。枚举时不持本缓存锁。 */
    SDL_JoystickID *list = SDL3_GetJoysticks(&count);
    AMCL_CACHE_LOCK();
    if (amcl_cache_open && request > amcl_published) {
        SDL_JoystickID *previous = joystick_list;
        joystick_list = list;
        num_joysticks = list ? count : 0;
        for (int i = 0; i < num_joysticks; ++i) AddJoystickID(joystick_list[i]);
        amcl_published = request;
        list = previous;
    }
    const int result = !amcl_cache_open ? 0 : (joystick_list ? num_joysticks : -1);
    AMCL_CACHE_UNLOCK();
    SDL3_free(list);
    AMCL_CACHE_LOCK();
    if (--amcl_enumerating == 0 && !amcl_cache_open) AMCL_CACHE_WAKE();
    AMCL_CACHE_UNLOCK();
    return result;
}

SDL_DECLSPEC int SDLCALL SDL_NumJoysticks(void)
{
    /* 新版 Controllable 在没有活动手柄时只查询设备数量。让系统的热插拔变更
     * 到达独立 SDL 的手柄驱动，再读取当前列表。这里不泵窗口事件。 */
    if (!AMCL_CurrentProcess()) return -1;
    AMCL_RefreshGamepads();
    return AMCL_ReadJoystickList();
}

static int GetIndexFromJoystickInstance(SDL_JoystickID id)
{
    int result = -1;
    AMCL_CACHE_LOCK();
    for (int i = 0; id && i < num_joysticks; ++i) {
        if (joystick_list[i] == id) { result = i; break; }
    }
    AMCL_CACHE_UNLOCK();
    return result;
}
