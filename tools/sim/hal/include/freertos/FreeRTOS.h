// Simulator stand-in for FreeRTOS. Tasks are cooperative: a task function
// runs inside the simulator's main loop until it would block (an empty
// queue receive, a delay), at which point the shim unwinds it with a C++
// exception and re-enters it from the top on a later pass once it can make
// progress. That keeps the native and WebAssembly builds single-threaded
// and deterministic. It works for task bodies of the form
//   for (;;) { if (xQueueReceive(q, &item, portMAX_DELAY)) handle(item); }
// which is the shape of every task the simulator runs (AsyncIO's worker).
// Mutexes and semaphores never block: with one thread they are always free.
#pragma once
#include <cstdint>
#include <cstddef>

typedef int BaseType_t;
typedef unsigned int UBaseType_t;
typedef uint32_t TickType_t;
typedef uint32_t StackType_t;
typedef void (*TaskFunction_t)(void*);
typedef struct sim_task* TaskHandle_t;
typedef struct sim_queue* QueueHandle_t;
typedef struct sim_queue* SemaphoreHandle_t;
typedef int portMUX_TYPE;

#define pdTRUE 1
#define pdFALSE 0
#define pdPASS 1
#define pdFAIL 0
#define errQUEUE_FULL 0
#define portMAX_DELAY ((TickType_t)0xffffffffUL)
#define portTICK_PERIOD_MS 1
#define portTICK_RATE_MS 1
#define configTICK_RATE_HZ 1000
#define configMAX_PRIORITIES 25
#define tskIDLE_PRIORITY 0
#define tskNO_AFFINITY 0x7fffffff
#define pdMS_TO_TICKS(ms) ((TickType_t)(ms))
#define portMUX_INITIALIZER_UNLOCKED 0
#define portENTER_CRITICAL(m) ((void)(m))
#define portEXIT_CRITICAL(m) ((void)(m))
#define portENTER_CRITICAL_ISR(m) ((void)(m))
#define portEXIT_CRITICAL_ISR(m) ((void)(m))
#define taskENTER_CRITICAL(m) ((void)(m))
#define taskEXIT_CRITICAL(m) ((void)(m))
#define portYIELD_FROM_ISR(...) ((void)0)
#define portDISABLE_INTERRUPTS() ((void)0)
#define portENABLE_INTERRUPTS() ((void)0)
#define spinlock_initialize(m) ((void)(m))
#define xPortGetCoreID() 1
#define xTaskGetIdleTaskHandleForCore(core) ((TaskHandle_t) nullptr)

// Tasks
BaseType_t xTaskCreatePinnedToCore(TaskFunction_t fn, const char* name, uint32_t stack,
                                   void* param, UBaseType_t prio, TaskHandle_t* out, BaseType_t core);
inline BaseType_t xTaskCreate(TaskFunction_t fn, const char* name, uint32_t stack, void* param,
                              UBaseType_t prio, TaskHandle_t* out) {
    return xTaskCreatePinnedToCore(fn, name, stack, param, prio, out, tskNO_AFFINITY);
}
void vTaskDelete(TaskHandle_t t);
void vTaskDelay(TickType_t ticks);
TickType_t xTaskGetTickCount();
inline TickType_t xTaskGetTickCountFromISR() { return xTaskGetTickCount(); }
TaskHandle_t xTaskGetCurrentTaskHandle();
inline UBaseType_t uxTaskGetStackHighWaterMark(TaskHandle_t) { return 4096; }
inline void vTaskSuspend(TaskHandle_t) {}
inline void vTaskResume(TaskHandle_t) {}
inline UBaseType_t uxTaskPriorityGet(TaskHandle_t) { return 1; }
inline void vTaskPrioritySet(TaskHandle_t, UBaseType_t) {}
inline const char* pcTaskGetName(TaskHandle_t) { return "sim"; }
inline void taskYIELD() {}
inline BaseType_t xTaskNotifyGive(TaskHandle_t) { return pdPASS; }
inline uint32_t ulTaskNotifyTake(BaseType_t, TickType_t) { return 0; }

#define taskSCHEDULER_SUSPENDED 0
#define taskSCHEDULER_NOT_STARTED 1
#define taskSCHEDULER_RUNNING 2
inline BaseType_t xTaskGetSchedulerState() { return taskSCHEDULER_RUNNING; }
inline uint32_t ulTaskGetIdleRunTimeCounterForCore(BaseType_t) { return 0; }
inline uint32_t ulTaskGetIdleRunTimeCounter() { return 0; }

// Queues
QueueHandle_t xQueueCreate(UBaseType_t length, UBaseType_t itemSize);
void vQueueDelete(QueueHandle_t q);
BaseType_t xQueueSend(QueueHandle_t q, const void* item, TickType_t wait);
BaseType_t xQueueSendToFront(QueueHandle_t q, const void* item, TickType_t wait);
BaseType_t xQueueReceive(QueueHandle_t q, void* out, TickType_t wait);
BaseType_t xQueuePeek(QueueHandle_t q, void* out, TickType_t wait);
UBaseType_t uxQueueMessagesWaiting(QueueHandle_t q);
UBaseType_t uxQueueSpacesAvailable(QueueHandle_t q);
BaseType_t xQueueReset(QueueHandle_t q);
#define xQueueSendToBack xQueueSend
#define xQueueOverwrite(q, item) xQueueSend((q), (item), 0)
inline BaseType_t xQueueSendFromISR(QueueHandle_t q, const void* item, BaseType_t* woken) {
    if (woken) *woken = pdFALSE;
    return xQueueSend(q, item, 0);
}
#define xQueueSendToBackFromISR xQueueSendFromISR
inline BaseType_t xQueueReceiveFromISR(QueueHandle_t q, void* out, BaseType_t* woken) {
    if (woken) *woken = pdFALSE;
    return xQueueReceive(q, out, 0);
}
#define uxQueueMessagesWaitingFromISR uxQueueMessagesWaiting

// Semaphores and mutexes (never block in the single-threaded simulator).
SemaphoreHandle_t xSemaphoreCreateMutex();
SemaphoreHandle_t xSemaphoreCreateBinary();
SemaphoreHandle_t xSemaphoreCreateCounting(UBaseType_t max, UBaseType_t initial);
#define xSemaphoreCreateRecursiveMutex xSemaphoreCreateMutex
#define xSemaphoreCreateMutexStatic(buf) xSemaphoreCreateMutex()
#define xSemaphoreCreateRecursiveMutexStatic(buf) xSemaphoreCreateMutex()
typedef int StaticSemaphore_t;
BaseType_t xSemaphoreTake(SemaphoreHandle_t s, TickType_t wait);
BaseType_t xSemaphoreGive(SemaphoreHandle_t s);
#define xSemaphoreTakeRecursive xSemaphoreTake
#define xSemaphoreGiveRecursive xSemaphoreGive
inline BaseType_t xSemaphoreGiveFromISR(SemaphoreHandle_t s, BaseType_t* woken) {
    if (woken) *woken = pdFALSE;
    return xSemaphoreGive(s);
}
inline BaseType_t xSemaphoreTakeFromISR(SemaphoreHandle_t s, BaseType_t* woken) {
    if (woken) *woken = pdFALSE;
    return xSemaphoreTake(s, 0);
}
void vSemaphoreDelete(SemaphoreHandle_t s);
UBaseType_t uxSemaphoreGetCount(SemaphoreHandle_t s);
inline TaskHandle_t xSemaphoreGetMutexHolder(SemaphoreHandle_t) { return nullptr; }

namespace sim {
// Runs every cooperative task that can make progress. Called once per
// simulator main-loop pass.
void freertos_pump();
}
