// Cooperative FreeRTOS for the simulator; see hal/include/freertos/FreeRTOS.h.
//
// A task runs from the top of its function each time it is scheduled. When
// it calls a blocking queue receive on an empty queue, or vTaskDelay, the
// call throws TaskYield; sim::freertos_pump() catches it, notes what the
// task waits for, and runs it again once that is satisfied. Local state of
// the task function does not survive a yield, which is fine for the
// "receive, handle, loop" bodies this is used for.
#include <freertos/FreeRTOS.h>
#include <Arduino.h>
#include <cstring>
#include <deque>
#include <list>
#include <string>
#include <vector>
#include <chrono>
#include <thread>

struct sim_queue {
    size_t itemSize = 0;
    size_t capacity = 0;
    std::deque<std::vector<uint8_t>> items;
    // Semaphore / mutex count (itemSize == 0).
    UBaseType_t count = 0;
    UBaseType_t maxCount = 1;
};

struct sim_task {
    TaskFunction_t fn;
    void* param;
    std::string name;
    sim_queue* waitQueue = nullptr;  // blocked on receive from this queue
    uint32_t wakeAtMs = 0;           // blocked in vTaskDelay until then
    bool deleted = false;
};

namespace {
struct TaskYield {};
std::list<sim_task*>& tasks() {
    static std::list<sim_task*> t;
    return t;
}
sim_task* g_current = nullptr;
}  // namespace

BaseType_t xTaskCreatePinnedToCore(TaskFunction_t fn, const char* name, uint32_t, void* param,
                                   UBaseType_t, TaskHandle_t* out, BaseType_t) {
    auto* t = new sim_task{fn, param, name ? name : "task"};
    tasks().push_back(t);
    if (out) *out = t;
    return pdPASS;
}

void vTaskDelete(TaskHandle_t t) {
    if (!t) t = g_current;
    if (!t) return;
    t->deleted = true;
    if (t == g_current) throw TaskYield();
}

void vTaskDelay(TickType_t ticks) {
    if (g_current) {
        g_current->wakeAtMs = millis() + ticks;
        throw TaskYield();
    }
#ifndef __EMSCRIPTEN__
    // Main loop: really wait, as delay() does on the device's loop task.
    if (ticks) std::this_thread::sleep_for(std::chrono::milliseconds(ticks));
#endif
}

TickType_t xTaskGetTickCount() { return millis(); }
TaskHandle_t xTaskGetCurrentTaskHandle() {
    static sim_task mainTask{nullptr, nullptr, "loopTask"};
    return g_current ? g_current : &mainTask;
}

QueueHandle_t xQueueCreate(UBaseType_t length, UBaseType_t itemSize) {
    auto* q = new sim_queue;
    q->itemSize = itemSize;
    q->capacity = length;
    return q;
}

void vQueueDelete(QueueHandle_t q) { delete q; }

static BaseType_t send(QueueHandle_t q, const void* item, TickType_t wait, bool front) {
    if (!q) return pdFALSE;
    // A blocking send on a full queue would wait for the consumer. With one
    // thread the consumer cannot run meanwhile, so let the queue grow past
    // its length instead; non-blocking sends still fail on a full queue,
    // which is what callers that handle "queue full" test for.
    if (q->items.size() >= q->capacity && wait == 0) return errQUEUE_FULL;
    std::vector<uint8_t> v((const uint8_t*)item, (const uint8_t*)item + q->itemSize);
    if (front) q->items.push_front(std::move(v));
    else q->items.push_back(std::move(v));
    return pdTRUE;
}

BaseType_t xQueueSend(QueueHandle_t q, const void* item, TickType_t wait) { return send(q, item, wait, false); }
BaseType_t xQueueSendToFront(QueueHandle_t q, const void* item, TickType_t wait) { return send(q, item, wait, true); }

BaseType_t xQueueReceive(QueueHandle_t q, void* out, TickType_t wait) {
    if (!q) return pdFALSE;
    if (q->items.empty()) {
        if (wait && g_current) {
            g_current->waitQueue = q;
            throw TaskYield();
        }
        return pdFALSE;
    }
    memcpy(out, q->items.front().data(), q->itemSize);
    q->items.pop_front();
    return pdTRUE;
}

BaseType_t xQueuePeek(QueueHandle_t q, void* out, TickType_t) {
    if (!q || q->items.empty()) return pdFALSE;
    memcpy(out, q->items.front().data(), q->itemSize);
    return pdTRUE;
}

UBaseType_t uxQueueMessagesWaiting(QueueHandle_t q) { return q ? (UBaseType_t)q->items.size() : 0; }
UBaseType_t uxQueueSpacesAvailable(QueueHandle_t q) {
    return q && q->items.size() < q->capacity ? (UBaseType_t)(q->capacity - q->items.size()) : 0;
}
BaseType_t xQueueReset(QueueHandle_t q) {
    if (q) q->items.clear();
    return pdPASS;
}

SemaphoreHandle_t xSemaphoreCreateMutex() {
    auto* s = new sim_queue;
    s->count = 1;
    s->maxCount = 0xffff;  // recursive takes nest
    return s;
}
SemaphoreHandle_t xSemaphoreCreateBinary() {
    auto* s = new sim_queue;
    s->count = 0;
    s->maxCount = 1;
    return s;
}
SemaphoreHandle_t xSemaphoreCreateCounting(UBaseType_t max, UBaseType_t initial) {
    auto* s = new sim_queue;
    s->count = initial;
    s->maxCount = max;
    return s;
}

// With a single thread nobody else can hold a mutex, so a take always
// succeeds; counts are kept so binary/counting semaphores still report
// "nothing given yet" to non-blocking takes.
BaseType_t xSemaphoreTake(SemaphoreHandle_t s, TickType_t wait) {
    if (!s) return pdFALSE;
    if (s->maxCount == 0xffff) return pdTRUE;  // mutex
    if (s->count == 0) {
        if (wait && g_current) {
            g_current->wakeAtMs = millis() + (wait == portMAX_DELAY ? 10 : wait);
            throw TaskYield();
        }
        return pdFALSE;
    }
    s->count--;
    return pdTRUE;
}
BaseType_t xSemaphoreGive(SemaphoreHandle_t s) {
    if (!s) return pdFALSE;
    if (s->maxCount == 0xffff) return pdTRUE;
    if (s->count >= s->maxCount) return pdFALSE;
    s->count++;
    return pdTRUE;
}
void vSemaphoreDelete(SemaphoreHandle_t s) { delete s; }
UBaseType_t uxSemaphoreGetCount(SemaphoreHandle_t s) { return s ? s->count : 0; }

namespace sim {

void freertos_pump() {
    for (auto it = tasks().begin(); it != tasks().end();) {
        sim_task* t = *it;
        if (t->deleted) {
            it = tasks().erase(it);
            delete t;
            continue;
        }
        bool ready = true;
        if (t->waitQueue && t->waitQueue->items.empty()) ready = false;
        if (t->wakeAtMs && int32_t(millis() - t->wakeAtMs) < 0) ready = false;
        if (ready) {
            t->waitQueue = nullptr;
            t->wakeAtMs = 0;
            g_current = t;
            try {
                t->fn(t->param);
                t->deleted = true;  // returned: FreeRTOS would abort, treat as exit
            } catch (const TaskYield&) {
            }
            g_current = nullptr;
        }
        ++it;
    }
}

}  // namespace sim
