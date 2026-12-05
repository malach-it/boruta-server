<template>
  <div class="ui upstream-form segment">
    <FormErrors v-if="upstream.errors" :errors="upstream.errors" />
    <form class="ui form" @submit.prevent="submit">
      <div ref="tabularMenu" class="ui top attached stackable tabular menu">
        <a id="general-configuration" @click="openTab" class="active item">General configuration</a>
        <a id="uris" @click="openTab" class="item">URIs</a>
        <a id="authorization" @click="openTab" class="item">Authorization</a>
        <a id="security" @click="openTab" class="item">Security</a>
        <a v-if="$slots.activity" id="activity" @click="openTab" class="item">Activity</a>
      </div>
      <div ref="form">
        <div ref="general-configuration" data-tab="general-configuration" class="ui bottom attached active tab segment">
          <h2>General configuration</h2>
          <div class="field" :class="{ 'error': upstream.errors?.node_name }">
            <label>Node</label>
            <select v-model="upstream.node_name" placeholder="global">
              <option :value="undefined" disabled>Select a node</option>
              <option value="global">global</option>
              <option v-for="name in availableNodeNames" :value="name" :key="name">{{ name }}</option>
            </select>
          </div>
          <div class="field" :class="{ 'error': upstream.errors?.virtual_host }">
            <label>Virtual host <i>(leave blank to match any)</i></label>
            <input type="text" v-model="upstream.virtual_host" placeholder="api.example.com">
          </div>
          <div class="field" :class="{ 'error': upstream.errors?.scheme }">
            <label>Scheme</label>
            <select v-model="upstream.scheme" placeholder="https">
              <option :value="undefined" disabled>Select a scheme</option>
              <option value="https">https</option>
              <option value="http">http</option>
            </select>
          </div>
          <div class="field" :class="{ 'error': upstream.errors?.host }">
            <label>Host</label>
            <input type="text" v-model="upstream.host" placeholder="host.test">
          </div>
          <div class="field" :class="{ 'error': upstream.errors?.port }">
            <label>Port</label>
            <input type="text" v-model="upstream.port" placeholder="443">
          </div>
        </div>
        <div ref="uris" data-tab="uris" class="ui bottom attached tab segment">
          <h2>URIs</h2>
          <div class="upstreams field" :class="{ 'error': upstream.errors?.uris }">
            <div v-for="(upstreamUri, index) in upstream.uris" class="field" :key="index">
              <div class="ui right icon input">
                <input type="text" v-model="upstreamUri.uri" placeholder="/matching (without trailing slash)" />
                <i v-on:click="deleteUpstreamUri(upstreamUri)" class="close icon"></i>
              </div>
            </div>
            <a v-on:click.prevent="addUpstreamUri()" class="ui tertiary fluid button">Add an upstream uri</a>
          </div>
          <div class="field">
            <div class="ui toggle checkbox">
              <input type="checkbox" v-model="upstream.strip_uri">
              <label>Strip URI</label>
            </div>
          </div>
        </div>
        <div ref="authorization" data-tab="authorization" class="ui bottom attached tab segment">
          <h3>Authorization</h3>
          <div class="field">
            <div class="ui toggle checkbox">
              <input type="checkbox" v-model="upstream.authorize">
              <label>Authorize</label>
            </div>
          </div>
          <div class="field" v-if="upstream.authorize" :class="{ 'error': upstream.errors?.authorization_type }">
            <label>Authorization type</label>
            <select :value="upstream.authorization_type" @change="setAuthorizationType($event.target.value)">
              <option :value="undefined" disabled>Select an authorization type</option>
              <option value="oauth_bearer">OAuth bearer token</option>
              <option value="oauth_session">OAuth cookie session</option>
              <option value="oauth_server_session">OAuth server session</option>
              <option value="http_basic">HTTP Basic credentials</option>
            </select>
            <div class="ui info message" v-if="upstream.authorization_type === 'http_basic'">
              Credentials are verified against users from the default backend and are not forwarded upstream.
            </div>
          </div>
          <div class="field" v-if="upstream.authorize && sessionFlows.length" :class="{ 'error': upstream.errors?.oauth_session_flow }">
            <label>Session authentication flow</label>
            <select v-model="upstream.oauth_session_flow">
              <option :value="undefined" disabled>Select a session authentication flow</option>
              <option v-for="[value, label] in sessionFlows" :key="value" :value="value">{{ label }}</option>
            </select>
          </div>
          <template v-if="serverSessionEnabled">
            <div class="field" :class="{ 'error': upstream.errors?.oauth_session_client_id }">
              <label for="upstream-oauth-client">OAuth client</label>
              <select id="upstream-oauth-client" v-model="upstream.oauth_session_client_id" :disabled="loadingClients" required>
                <option :value="null" disabled>{{ loadingClients ? 'Loading clients…' : 'Select an OAuth client' }}</option>
                <option v-if="savedClientMissing" :value="upstream.oauth_session_client_id">{{ upstream.oauth_session_client_id }}</option>
                <option v-for="client in oauthClients" :key="client.id" :value="client.id">{{ client.name || client.id }}</option>
              </select>
              <p v-if="clientLoadError">Could not load OAuth clients. <button type="button" class="ui mini button" @click="loadOAuthClients">Retry</button></p>
              <p v-else-if="oauthClientsLoaded && !oauthClients.length">No clients have the Authorization code grant enabled.</p>
              <p>Enable the Authorization code grant on this client. The gateway uses the client’s PKCE setting. Public clients require PKCE.</p>
            </div>
            <div class="field" :class="{ 'error': upstream.errors?.oauth_session_redirect_uri }">
              <label>Redirect URI</label>
              <input type="url" v-model="upstream.oauth_session_redirect_uri" placeholder="https://gateway.example/app/oauth/callback" required />
              <p>Register this URI on the client. It must route through this upstream on the gateway.</p>
            </div>
          </template>
          <div class="field" v-if="upstream.authorize && sessionFlows.length && upstream.oauth_session_flow?.includes('presentation')" :class="{ 'error': upstream.errors?.oauth_session_wallet_uri }">
            <label>Wallet URI</label>
            <input type="text" v-model="upstream.oauth_session_wallet_uri" placeholder="https://wallet.example.com/authorize" />
            <p v-if="['wallet_initiated_presentation', 'wallet_initiated_hybrid_presentation'].includes(upstream.oauth_session_flow)">Leave empty to use the issuer’s wallet.</p>
            <p v-else>Leave empty to use this gateway’s session callback.</p>
          </div>
          <div class="field" v-if="upstream.authorize && upstream.authorization_type === 'http_basic'">
            <div class="ui toggle checkbox">
              <input type="checkbox" v-model="upstream.forward_basic_auth_token">
              <label>Forward Basic auth access token</label>
            </div>
            <div class="ui info message">
              Forwards a bearer access token authorization header to the upstream
            </div>
          </div>
          <div class="field" v-if="upstream.authorize" :class="{ 'error': upstream.errors?.required_scopes }">
            <label>Required scopes <i>(leave empty to not filter)</i></label>
            <GatewayScopesField :currentScopes="upstream.required_scopes" @delete-scope="deleteScope" @add-scope="addScope" />
          </div>
          <div v-if="upstream.authorize">
            <h4>Error templates</h4>
            <div class="field" :class="{ 'error': upstream.errors?.error_content_type }">
              <label>Error content type</label>
              <input type="text" v-model="upstream.error_content_type" placeholder="application/json">
            </div>
            <div class="field" :class="{ 'error': upstream.errors?.forbidden_response }">
              <label>Forbidden response</label>
              <div class="error-response-editor">
                <TextEditor :content="upstream.forbidden_response" @codeUpdate="setForbiddenResponse" />
              </div>
            </div>
            <div class="field" :class="{ 'error': upstream.errors?.unauthorized_response }">
              <label>Unauthorized response</label>
              <div class="error-response-editor">
                <TextEditor :content="upstream.unauthorized_response" @codeUpdate="setUnauthorizedResponse" />
              </div>
            </div>
            <h3>Forwarded authorization</h3>
            <div class="ui segment">
              <div class="inline fields" :class="{ 'error': upstream.errors?.forwarded_token_signature_alg }">
                <label>Forwarded token signature algorithm</label>
                <div class="field" v-for="alg in forwardedTokenSignatureAlgorithms" :key="alg">
                  <div class="ui radio checkbox">
                    <label>{{ alg }}</label>
                    <input type="radio" v-model="upstream.forwarded_token_signature_alg" :value="alg" />
                  </div>
                </div>
              </div>
            </div>
            <div v-if="isHsAlgorithm" class="field" :class="{ 'error': upstream.errors?.forwarded_token_secret }">
              <label>Forwarded token secret <em>(leave blank to autogenerate)</em></label>
              <input type="text" v-model="upstream.forwarded_token_secret" placeholder="text">
            </div>
            <div v-if="isRsAlgorithm">
              <div class="field" :class="{ 'error': upstream.errors?.forwarded_token_private_key }">
                <label>Forwarded token private key <em>(leave blank to autogenerate)</em></label>
                <textarea v-model="upstream.forwarded_token_private_key"></textarea>
              </div>
              <div class="field" :class="{ 'error': upstream.errors?.forwarded_token_public_key }">
                <label>Forwarded token public key</label>
                <textarea v-model="upstream.forwarded_token_public_key"></textarea>
              </div>
            </div>
          </div>
        </div>
      <div ref="security" data-tab="security" class="ui bottom attached tab segment">
          <h3>Mutual TLS</h3>
          <div class="field" :class="{ 'error': upstream.errors?.mtls_enabled }">
            <div class="ui toggle checkbox">
              <input type="checkbox" v-model="upstream.mtls_enabled">
              <label>Enable mutual TLS toward upstream</label>
            </div>
          </div>
          <h3>Rate limiting</h3>
          <div class="field">
            <div class="ui toggle checkbox">
              <input type="checkbox" v-model="upstream.rate_limit_enabled">
              <label>Enable rate limiting</label>
            </div>
          </div>
          <div v-if="upstream.rate_limit_enabled">
            <div class="field" :class="{ 'error': upstream.errors?.rate_limit_count }">
              <label>Request count</label>
              <input type="number" v-model="upstream.rate_limit_count" min="1" placeholder="10">
            </div>
            <div class="field" :class="{ 'error': upstream.errors?.rate_limit_time_unit }">
              <label>Time unit</label>
              <select v-model="upstream.rate_limit_time_unit">
                <option :value="undefined" disabled>Select a time unit</option>
                <option v-for="unit in rateLimitTimeUnits" :key="unit" :value="unit">{{ unit }}</option>
              </select>
            </div>
            <div class="field" :class="{ 'error': upstream.errors?.rate_limit_penality }">
              <label>Penality (ms)</label>
              <input type="number" v-model="upstream.rate_limit_penality" min="0" placeholder="500">
            </div>
            <div class="field" :class="{ 'error': upstream.errors?.rate_limit_timeout }">
              <label>Timeout (ms)</label>
              <input type="number" v-model="upstream.rate_limit_timeout" min="0" placeholder="5000">
            </div>
            <div class="field" :class="{ 'error': upstream.errors?.rate_limit_memory_length }">
              <label>Memory length</label>
              <input type="number" v-model="upstream.rate_limit_memory_length" min="1" placeholder="50">
            </div>
          </div>
          <h3>Noise cancelling</h3>
          <div class="field">
            <div class="ui toggle checkbox">
              <input type="checkbox" v-model="upstream.noise_cancelling_enabled">
              <label>Enable noise cancelling</label>
            </div>
          </div>
          <div class="field" :class="{ 'error': upstream.errors?.openapi_spec }">
            <label>OpenAPI specification (JSON or YAML)</label>
            <input type="file" accept="application/json,application/yaml,text/yaml,.json,.yaml,.yml" @change="setOpenapiSpec">
            <div class="ui info message">
              The definition is used to train Phi and is not stored.
              <span v-if="upstream.noise_cancelling_configured">A trained model is currently configured.</span>
            </div>
          </div>
        </div>
      </div>
      <div v-if="$slots.activity" ref="activity" data-tab="activity" class="ui bottom attached tab segment">
        <slot v-if="activeTab === 'activity'" name="activity" />
      </div>
      <div class="actions" v-if="activeTab !== 'activity'">
        <button class="ui right floated primary button" :class="{ loading: upstream.loading }" :disabled="upstream.loading" type="submit">{{ action }}</button>
      </div>
    </form>
  </div>
</template>

<script>
import Scope from '../../models/scope.model'
import Upstream from '../../models/upstream.model'
import GatewayScopesField from '../../components/Forms/GatewayScopesField.vue'
import FormErrors from '../../components/Forms/FormErrors.vue'
import TextEditor from '../../components/Forms/TextEditor.vue'

const sessionFlowsByType = {
  oauth_session: [
    ['implicit', 'Implicit grant'],
    ['verifiable_presentation', 'Verifiable presentation'],
    ['wallet_initiated_presentation', 'Wallet-initiated presentation']
  ],
  oauth_server_session: [
    ['authorization_code', 'Authorization code grant'],
    ['hybrid_code_id_token', 'OpenID Connect hybrid (code + ID token)'],
    ['verifier_initiated_hybrid_presentation', 'Verifier-initiated hybrid presentation (code + ID token)'],
    ['wallet_initiated_hybrid_presentation', 'Wallet-initiated hybrid presentation (code + ID token)']
  ]
}

export default {
  name: 'upstream-form',
  props: ['upstream', 'action'],
  emits: ['submit', 'back'],
  components: {
    FormErrors,
    GatewayScopesField,
    TextEditor
  },
  data () {
    return {
      activeTab: 'general-configuration',
      nodeNames: [],
      oauthClients: [],
      oauthClientsLoaded: false,
      loadingClients: false,
      clientLoadError: false,
      forwardedTokenSignatureAlgorithms: Upstream.forwardedTokenSignatureAlgorithms,
      rateLimitTimeUnits: Upstream.rateLimitTimeUnits
    }
  },
  mounted () {
    Upstream.nodeList().then(nodes => this.nodeNames = nodes)
  },
  computed: {
    serverSessionEnabled () {
      return this.upstream.authorize && this.upstream.authorization_type === 'oauth_server_session'
    },
    savedClientMissing () {
      const id = this.upstream.oauth_session_client_id
      return id && !this.oauthClients.some(client => client.id === id)
    },
    sessionFlows () {
      return sessionFlowsByType[this.upstream.authorization_type] ?? []
    },
    availableNodeNames () {
      return Array.from(new Set([this.upstream.node_name, ...this.nodeNames]))
        .filter((name) => name && name !== 'global')
    },
    isHsAlgorithm () {
      return this.upstream.forwarded_token_signature_alg?.match(/HS/)
    },
    isRsAlgorithm () {
      return this.upstream.forwarded_token_signature_alg?.match(/RS/)
    }
  },
  methods: {
    async loadOAuthClients () {
      this.loadingClients = true
      this.clientLoadError = false
      try {
        this.oauthClients = await Upstream.oauthClients()
        this.oauthClientsLoaded = true
      } catch {
        this.clientLoadError = true
      } finally {
        this.loadingClients = false
      }
    },
    setAuthorizationType (type) {
      this.upstream.authorization_type = type
      if (this.sessionFlows.length && !this.sessionFlows.some(([value]) => value === this.upstream.oauth_session_flow)) {
        this.upstream.oauth_session_flow = type === 'oauth_server_session' ? 'authorization_code' : 'verifiable_presentation'
      }
    },
    submit () {
      this.$emit('submit')
    },
    back () {
      this.$emit('back')
    },
    addUpstreamUri () {
      this.upstream.uris.push({})
    },
    deleteUpstreamUri (uri) {
      this.upstream.uris.splice(
        this.upstream.uris.indexOf(uri),
        1
      )
    },
    async setOpenapiSpec ({ target }) {
      const [file] = target.files
      this.upstream.openapi_spec = file ? await file.text() : null
    },
    addScope () {
      this.upstream.required_scopes.push({ model: new Scope(), method: 'GET' })
    },
    deleteScope (scope) {
      this.upstream.required_scopes.splice(
        this.upstream.required_scopes.indexOf(scope),
        1
      )
    },
    setForbiddenResponse (content) {
      this.upstream.forbidden_response = content
    },
    setUnauthorizedResponse (content) {
      this.upstream.unauthorized_response = content
    },
    openTab (e) {
      const tab = e.target.id
      this.activeTab = tab
      Array.from(this.$refs.tabularMenu.getElementsByClassName('item')).forEach(e => {
        if (e.id == tab) {
          e.classList.add('active')
          this.$refs[e.id].classList.add('active')
        } else {
          e.classList.remove('active')
          this.$refs[e.id].classList.remove('active')
        }
      })
    }
  },
  watch: {
    serverSessionEnabled: {
      immediate: true,
      handler (enabled) {
        if (enabled && !this.oauthClientsLoaded && !this.loadingClients) this.loadOAuthClients()
      }
    },
    'upstream.errors': {
      deep: true,
      handler (errors) {
        setTimeout(() => {
          Array.from(this.$refs.tabularMenu.getElementsByClassName('error')).forEach(e => {
            e.classList.remove('error')
          })
          Array.from(this.$refs.form.getElementsByClassName('error')).forEach(elt => {
            const tab = elt.closest('.tab').getAttribute('data-tab')
            this.$refs.tabularMenu.querySelector('#' + tab).classList.add('error')
          })
        }, 100)
      }
    }
  }
}
</script>

<style scoped lang="scss">
.upstream-form {
  .error-response-editor {
    height: 220px;
  }

  .field {
    position: relative;
    &.upstreams input {
      margin-right: 3em;
    }
  }
  .ui.icon.input>i.icon.close {
    cursor: pointer;
    pointer-events: all;
    position: absolute;
  }
  .authorized-scopes-select {
    margin-right: 3em;
  }
}
</style>
