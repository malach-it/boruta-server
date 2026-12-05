<template>
  <div class="dashboard">
    <div class="container">
      <div class="ui error message" v-if="error">
        {{ error }}
      </div>
      <form class="ui dates form">
        <div class="ui stackable grid">
          <div class="four wide request-times column">
            <h1>Requests</h1>
          </div>
          <div class="five wide request-times column">
            <input type="datetime-local" v-model="dateFilter.startAt" :disabled="pending" />
          </div>
          <div class="five wide request-times column">
            <input type="datetime-local" v-model="dateFilter.endAt" :disabled="pending" />
          </div>
          <div class="two wide request-times column">
            <button class="ui fluid tertiary button" @click="getLogs()" :disabled="pending">Filter</button>
          </div>
        </div>
      </form>
      <div class="ui error message" v-if="fetchError">
        An error has occured when fetching logs, message: {{ fetchError }}.
      </div>
      <div class="ui dashboard-content segment" :class="{ loading: pending }" :aria-busy="pending">
        <div class="ui requests form">
          <div class="ui stackable grid">
            <div class="ten wide filter-form column">
              <div class="field">
                <label>Text search</label>
                <div class="ui icon input">
                  <input
                    type="search"
                    v-model="requestsFilter.text"
                    @keyup.enter="getLogs()"
                    placeholder="Search log messages"
                    :disabled="pending"
                  />
                  <i class="search icon"></i>
                </div>
              </div>
              <div class="field">
                <label>Application</label>
                <select @change="getLogs()" v-model="requestsFilter.application" :disabled="pending">
                  <option :value="undefined" disabled>Select an application</option>
                  <option :value="application" v-for="application in requestsFiltersData.applications">{{ application }}</option>
                </select>
              </div>
              <div class="three fields">
                <div class="field">
                  <label>Request label</label>
                  <select @change="getLogs()" v-model="requestsFilter.label" :disabled="pending">
                    <option :value="undefined" disabled>Select a request label</option>
                    <option value="">All request labels</option>
                    <option :value="label" v-for="label in requestsFiltersData.labels">{{ label }}</option>
                  </select>
                </div>
                <div class="field">
                  <label>HTTP status</label>
                  <select @change="getLogs()" v-model="requestsFilter.statusCode" :disabled="pending">
                    <option :value="undefined" disabled>Select an HTTP status</option>
                    <option value="">All HTTP statuses</option>
                    <option :value="statusCode" v-for="statusCode in requestsFiltersData.statusCodes">{{ statusCode }}</option>
                  </select>
                </div>
                <div class="field">
                  <label>Request method</label>
                  <select @change="getLogs()" v-model="requestsFilter.method" :disabled="pending">
                    <option :value="undefined" disabled>Select a request method</option>
                    <option value="">All request methods</option>
                    <option :value="method" v-for="method in requestsFiltersData.methods">{{ method }}</option>
                  </select>
                </div>
              </div>
            </div>
            <div class="six wide log-count column">
              <div class="counts">
                <label>Log count <span>{{ logCount }}</span></label>
              </div>
            </div>
          </div>
        </div>
      </div>
      <div class="ui segment">
        <div class="ui stackable grid">
          <div class="ten wide request-times column">
            <LineChart :chartData="requestCounts" :options="requestCountsOptions" height="500" :key="graphRerenders" />
          </div>
          <div class="six wide status-codes column">
            <PieChart :chart-data="statusCodes" :options="statusCodesOptions" :key="graphRerenders" />
          </div>
          <div class="sixteen wide request-times column">
            <LineChart :chartData="requestTimes" :options="requestTimesOptions" height="500" :key="graphRerenders" />
          </div>
        </div>
        <h3>Log trail</h3>
        <div class="ui error message" v-if="overflow">
          This interface is limited to read at most {{ maxLogLines }} log lines, later log lines are skipped.
        </div>
        <div class="ui logs segment">
          <pre>{{ requestLogs.join('\n') }}</pre>
        </div>
      </div>
    </div>
  </div>
</template>

<script>
import { uniq } from 'lodash'
import { LineChart, PieChart } from "vue-chart-3"
import { Chart, registerables } from 'chart.js'
import moment from 'moment'
import 'chartjs-adapter-moment'
import RequestLogStats from '../../models/request-log-stats.model'

Chart.register(...registerables)

const MAX_LOG_LINES = 10000 // from backend limit
const MAX_GRAPH_REQUEST_LABELS = 50
const OTHER_REQUEST_LABEL = 'other'

function defaultDateFilter() {
  const currentHour = moment().utc()

  return {
    startAt: currentHour.clone().startOf('hour').format("yyyy-MM-DDTHH:mm"),
    endAt: currentHour.clone().endOf('hour').format("yyyy-MM-DDTHH:mm")
  }
}

function dateFilterFromQuery(query) {
  return {
    ...defaultDateFilter(),
    ...(query.startAt ? { startAt: query.startAt } : {}),
    ...(query.endAt ? { endAt: query.endAt } : {})
  }
}

export default {
  name: 'requests',
  components: {
    LineChart,
    PieChart
  },
  data() {
    return {
      overflow: false,
      pending: false,
      error: false,
      maxLogLines: MAX_LOG_LINES,
      timeScaleUnit: 'minute',
      requestLogs: [],
      logCount: 0,
      graphRerenders: 0,
      requestsFiltersData: {
        applications: ['boruta_web', 'boruta_identity', 'boruta_gateway', 'boruta_admin'],
        labels: [],
        statusCodes: [],
        methods: []
      },
      dateFilter: dateFilterFromQuery(this.$route.query),
      requestsFilter: {
        application: this.$route.query.application || 'boruta_web',
        label: this.$route.query.label || '',
        statusCode: this.$route.query.statusCode || '',
        method: this.$route.query.method || '',
        text: this.$route.query.text || ''
      },
      statusCodes: {
        labels: [],
        datasets: []
      },
      requestTimes: {
        labels: [],
        datasets: []
      },
      requestCounts: {
        labels: [],
        datasets: []
      },
      statusCodesOptions: {
        animation: false,
        cutout: '30%',
        plugins: {
          title: {
            display: true,
            text: 'Status codes'
          },
          legend: {
            display: false
          }
        }
      },
      requestTimesOptions: {
        animation: false,
        plugins: {
          title: {
            display: true,
            text: 'Average request time (ms)'
          },
          legend: {
            align: 'start',
            position: 'bottom'
          }
        },
        scales: {
          x: {
            type: 'timeseries',
            time: {
              unit: this.timeScaleUnit || 'minute',
              round: true
            }
          }
        }
      }
    }
  },
  computed: {
    requestCountsOptions() {
      return {
        animation: false,
        plugins: {
          title: {
            display: true,
            text: `Requests per ${this.timeScaleUnit}`
          },
          legend: {
            align: 'start',
            position: 'bottom'
          }
        },
        scales: {
          x: {
            type: 'timeseries',
            time: {
              unit: this.timeScaleUnit || 'minute',
              round: true
            }
          }
        }
      }
    }
  },
  async mounted() {
    this.overflow = false
    this.resetGraphs()
    this.resetFilters()
    this.getLogStats()
    this.render()
  },
  methods: {
    getLogs() {
      this.applyFilters()
    },
    applyFilters() {
      const query = {
        ...this.$route.query,
        ...this.dateFilter,
        ...this.requestsFilter
      }

      this.$router.push({ path: this.$route.path, query })
    },
    resetGraphs() {
      this.requestCounts = { labels: [], datasets: [] }
      this.statusCodes = { labels: [], datasets: [] }
      this.requestTimes = { labels: [], datasets: [] }
    },
    resetFilters() {
      this.requestsFiltersData.labels = []
      this.requestsFiltersData.statusCodes = []
      this.requestsFiltersData.methods = []
      if (!this.requestsFilter.label.match(this.requestsFilter.application)) {
        this.requestsFilter.label = ''
      }
    },
    getLogStats() {
      this.pending = true
      this.error = false
      RequestLogStats.all({
        ...this.requestsFilter,
        ...this.dateFilter
      }).then(({
        time_scale_unit,
        overflow,
        log_lines,
        log_count,
        request_counts,
        status_codes,
        request_times,
        labels,
        methods
      }) => {
        this.timeScaleUnit = time_scale_unit
        this.overflow = overflow
        this.requestLogs = log_lines
        this.logCount = log_count
        this.requestsFiltersData.labels = labels

        const graphStats = limitGraphRequestLabels({
          requestCounts: request_counts,
          statusCodes: status_codes,
          requestTimes: request_times
        })

        this.requestsFiltersData.statusCodes = uniq(Object.values(status_codes).flatMap(Object.keys)).sort()
        this.requestsFiltersData.methods = methods
        this.populateRequestCounts(graphStats.requestCounts)
        this.populateStatusCodes(graphStats.statusCodes)
        this.populateRequestTimes(graphStats.requestTimes)
      }).catch(error => this.error = error.message)
        .finally(() => { this.pending = false })
    },
    render() {
      this.graphRerenders += 1
    },
    populateRequestCounts(stats) {
      Object.keys(stats).forEach(currentLabel => {
        const labels = uniq(Object.values(stats).flatMap(Object.keys)).sort()
        this.requestCounts.labels = labels

        let dataset = this.requestCounts.datasets.find(({ label }) => {
          return label === currentLabel
        })
        if (!dataset) {
          dataset = {
            label: currentLabel,
            borderColor: stringToColor(currentLabel),
            backgroundColor: stringToColor(currentLabel),
            fill: false,
            lineTension: 0,
            data: []
          }
          this.requestCounts.datasets.push(dataset)
        }

        Object.keys(stats[currentLabel]).map(timestamp => {
          dataset.data[labels.indexOf(timestamp)] = stats[currentLabel][timestamp]
        })

        this.requestCounts.datasets.forEach(dataset => {
          dataset.data = dataset.data.map(value => value === 0 ? NaN : value)
        })
      })
    },
    populateStatusCodes(stats) {
      const labels = uniq(Object.values(stats).flatMap(Object.keys))
      this.statusCodes.labels = labels

      Object.keys(stats).forEach(currentLabel => {
        let dataset = this.statusCodes.datasets.find(({ label }) => {
          return label === currentLabel
        })
        if (!dataset) {
          dataset = {
            label: currentLabel,
            backgroundColor: stringToColor(currentLabel),
            data: []
          }
          this.statusCodes.datasets.push(dataset)
        }

        Object.keys(stats[currentLabel]).map(statusCode => {
          dataset.data[labels.indexOf(statusCode)] = stats[currentLabel][statusCode]
        })

        dataset.data = dataset.data.map(value => value === 0 ? NaN : value)
      })
    },
    populateRequestTimes(stats) {
      Object.keys(stats).forEach(currentLabel => {
        const labels = uniq(Object.values(stats).flatMap(Object.keys)).sort()
        this.requestTimes.labels = labels

        let dataset = this.requestTimes.datasets.find(({ label }) => {
          return label === currentLabel
        })
        if (!dataset) {
          dataset = {
            label: currentLabel,
            borderColor: stringToColor(currentLabel),
            backgroundColor: stringToColor(currentLabel),
            fill: false,
            lineTension: 0,
            data: []
          }
          this.requestTimes.datasets.push(dataset)
        }

        Object.keys(stats[currentLabel]).map(timestamp => {
          dataset.data[labels.indexOf(timestamp)] = stats[currentLabel][timestamp]
        })

        this.requestTimes.datasets.forEach(dataset => {
          dataset.data = dataset.data.map(value => value === 0 ? NaN : value)
        })
      })
    }
  },
  watch: {
    $route(to, from) {
      if (to.name !== 'request-logs') return

      this.dateFilter = dateFilterFromQuery(to.query)

      this.requestsFilter = {
        application: to.query.application || 'boruta_web',
        label: to.query.label || '',
        statusCode: to.query.statusCode || '',
        method: to.query.method || '',
        text: to.query.text || ''
      }

      this.overflow = false
      this.resetGraphs()
      this.resetFilters()
      this.getLogStats()
      this.render()
    }
  },
  beforeRouteLeave() {
    this.resetGraphs()
  }
}

function stringToColor(str) {
  let hash = 0
  for (let i = 0; i < str.length; i++) {
    hash = str.charCodeAt(i) + ((hash << 5) - hash)
  }
  let colour = '#'
  for (let i = 0; i < 3; i++) {
    const value = (hash >> (i * 8)) & 0xFF
    colour += ('00' + value.toString(16)).substr(-2)
  }
  return colour
}

function limitGraphRequestLabels({ requestCounts, statusCodes, requestTimes }) {
  const requestLabels = Object.keys(requestCounts)

  if (requestLabels.length <= MAX_GRAPH_REQUEST_LABELS) {
    return { requestCounts, statusCodes, requestTimes }
  }

  const displayedLabels = requestLabels
    .sort((firstLabel, secondLabel) => {
      const countDifference = total(requestCounts[secondLabel]) - total(requestCounts[firstLabel])
      return countDifference || firstLabel.localeCompare(secondLabel)
    })
    .slice(0, MAX_GRAPH_REQUEST_LABELS - 1)

  return {
    requestCounts: groupSummedStats(requestCounts, displayedLabels),
    statusCodes: groupSummedStats(statusCodes, displayedLabels),
    requestTimes: groupRequestTimes(requestTimes, requestCounts, displayedLabels)
  }
}

function groupSummedStats(stats, displayedLabels) {
  const displayedLabelSet = new Set(displayedLabels)

  return Object.entries(stats).reduce((groupedStats, [requestLabel, values]) => {
    const graphLabel = displayedLabelSet.has(requestLabel) ? requestLabel : OTHER_REQUEST_LABEL
    groupedStats[graphLabel] = groupedStats[graphLabel] || {}

    Object.entries(values).forEach(([key, value]) => {
      groupedStats[graphLabel][key] = (groupedStats[graphLabel][key] || 0) + value
    })

    return groupedStats
  }, {})
}

function groupRequestTimes(requestTimes, requestCounts, displayedLabels) {
  const displayedLabelSet = new Set(displayedLabels)

  const groupedTimes = Object.entries(requestTimes).reduce(
    (groupedStats, [requestLabel, values]) => {
      const graphLabel = displayedLabelSet.has(requestLabel) ? requestLabel : OTHER_REQUEST_LABEL
      groupedStats[graphLabel] = groupedStats[graphLabel] || {}

      Object.entries(values).forEach(([timestamp, requestTime]) => {
        const requestCount = requestCounts[requestLabel]?.[timestamp] || 1
        const current = groupedStats[graphLabel][timestamp] || { total: 0, count: 0 }

        groupedStats[graphLabel][timestamp] = {
          total: current.total + requestTime * requestCount,
          count: current.count + requestCount
        }
      })

      return groupedStats
    },
    {}
  )

  return Object.entries(groupedTimes).reduce((averages, [requestLabel, values]) => {
    averages[requestLabel] = Object.entries(values).reduce(
      (requestLabelAverages, [timestamp, { total, count }]) => {
        requestLabelAverages[timestamp] = total / count
        return requestLabelAverages
      },
      {}
    )
    return averages
  }, {})
}

function total(values) {
  return Object.values(values).reduce((sum, value) => sum + value, 0)
}
</script>

<style scoped lang="scss">
.dashboard {
  position: relative;
  .dashboard-content.loading {
    min-height: 12rem;
  }
  .dates.form {
    margin-bottom: 1em;
  }
  .logs.segment {
    overflow: hidden;
    overflow-x: scroll;
    overflow-y: scroll;
    max-height: 30vh;
    pre {
      overflow: visible !important;
    }
  }
  .dates.form {
    button {
      font-size: 1.08rem!important;
    }
  }
  .status-codes {
    display: flex!important;
    align-items: center;
    justify-content: center;
  }
  .log-count {
    display: flex!important;
    align-items: center;
    justify-content: center;
    flex-direction: column;
    .counts {
      padding: 1rem;
      text-align: center;
    }
    label {
      display: block;
      font-size: 1.3rem;
      margin: .5rem;
      span {
        font-weight: bold;
        display: block;
        font-size: 1.5rem;
      }
    }
  }
}
</style>
