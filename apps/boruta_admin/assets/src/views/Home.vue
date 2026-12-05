<template>
  <div class="home">
    <div class="ui container">
      <div class="ui segment">
        <div class="ui four column stackable grid form">
          <div class="column" v-for="scope in adminScopes" :key="scope.name">
            <div class="ui scope checkbox" :class="{ 'authorized': authorizedScopes.includes(scope.name) }">
              <input
                type="checkbox"
                :id="`admin-scope-${scope.name}`"
                :value="scope.name"
                v-model="selectedAdminScopes"
                @change="setRequestedScope" />
              <label :for="`admin-scope-${scope.name}`">
                {{ scope.label }}
                <span class="scope-name">{{ scope.name }}</span>
              </label>
            </div>
          </div>
        </div>
        <div class="ui two buttons scope-actions">
          <button class="ui button" @click="selectAllScopes">Select all</button>
          <button class="ui button" @click="selectNoScopes">None</button>
        </div>
        <div class="ui warning message">
          <div class="header">Browser token security</div>
          <p>
            This administration interface receives access tokens through the OAuth front channel and stores them in browser local storage. Tokens may be exposed to browser history or to scripts running on this origin. Use this interface only over HTTPS on a trusted device and origin, and sign out when you are finished.
          </p>
        </div>
        <button class="ui fluid secondary button login-button" @click="login">Login</button>
      </div>
      <div class="ui center aligned segment">
        <h2>Welcome to boruta administration</h2>
        <div class="ui three column stackable grid">
          <div class="column">
            <router-link :to="{ name: 'dashboard' }" class="ui placeholder highlightable segment">
              <div class="ui icon header">
                <i class="chart area icon"></i>
                Dashboard
              </div>
            </router-link>
          </div>
          <div class="column">
            <router-link :to="{ name: 'upstreams' }" class="ui placeholder highlightable segment">
              <div class="ui icon header">
                <i class="server icon"></i>
                Upstreams
              </div>
            </router-link>
          </div>
          <div class="column">
            <router-link :to="{ name: 'clients' }" class="ui placeholder highlightable segment">
              <div class="ui icon header">
                <i class="certificate icon"></i>
                Clients
              </div>
            </router-link>
          </div>
          <div class="column">
            <router-link :to="{ name: 'identity-providers' }" class="ui placeholder highlightable segment">
              <div class="ui icon header">
                <i class="users icon"></i>
                Identity providers
              </div>
            </router-link>
          </div>
          <div class="column">
            <router-link :to="{ name: 'scopes' }" class="ui placeholder highlightable segment">
              <div class="ui icon header">
                <i class="cogs icon"></i>
                Scopes
              </div>
            </router-link>
          </div>
          <div class="column">
            <router-link :to="{ name: 'configuration' }" class="ui placeholder highlightable segment">
              <div class="ui icon header">
                <i class="columns icon"></i>
                Configuration
              </div>
            </router-link>
          </div>
        </div>
      </div>
      <div class="ui center aligned segment">
        <div class="ui segment">
          <router-link class="ui fluid primary button" :to="{ name: 'configuration-file-upload', params: { type: 'example-configuration-file' } }">Load example configuration</router-link>
        </div>
        <div class="ui info message">
          <h2>Example decentralized identity flow</h2>
          <p>Use integrated <a target="_blank" :href="walletUrl">web wallet</a> to request, store, and present verifiable credentials</p>
          <p>In order to execute example decentralized identity flows, you must generate client did first - <router-link :to="{ name: 'edit-client', params: { clientId: '00000000-0000-0000-0000-000000000001' } }">client configuration</router-link></p>
          <hr />
          <div class="ui form segment">
            <h3>Verifiable credential issuance</h3>
            <div class="field">
              <label>Select a wallet</label>
              <select v-model="issuanceRedirectUri">
                <option :value="undefined" disabled>Select a wallet</option>
                <option :value="walletRedirectUri">Internal wallet</option>
                <option value="openid-credential-offer://">Mobile wallet</option>
              </select>
            </div>
            <a class="ui fluid primary button" target="_blank" :href="preauthorizeUrl">Trigger example pre-authorized code flow with associated boruta wallet (load example data first)</a>
            <hr />
            <a class="ui fluid primary button" target="_blank" :href="presentationPreauthorizeUrl">Trigger example pre-authorized code with presentation flow with associated boruta wallet (load example data first)</a>
          </div>
          <div class="ui form segment">
            <h3>Verifiable credential presentation</h3>
            <div class="field">
              <label>Select a wallet</label>
              <select v-model="presentationRedirectUri">
                <option :value="undefined" disabled>Select a wallet</option>
                <option :value="walletRedirectUri">Internal wallet</option>
                <option value="openid4vp://">Mobile wallet</option>
              </select>
            </div>
            <a class="ui fluid primary button" target="_blank" :href="presentationUrl">Trigger example presentation with associated boruta wallet (issue example credential first)</a>
            <hr />
            <a class="ui fluid primary button" target="_blank" :href="walletInitiatedPresentationUrl">Trigger example wallet initiated presentation with associated boruta wallet (issue example credential first)</a>
          </div>
        </div>
      </div>
    </div>
  </div>
</template>

<script>
import oauth from '../services/oauth.service'

export default {
  name: 'home',
  data () {
    const walletRedirectUri = new URL('/accounts/wallet', window.env.BORUTA_OAUTH_BASE_URL).toString()
    return {
      walletRedirectUri,
      issuanceRedirectUri: walletRedirectUri,
      presentationRedirectUri: walletRedirectUri,
      selectedAdminScopes: oauth.requestedScope.split(' ')

    }
  },
  computed: {
    adminScopes () {
      return oauth.adminScopes
    },
    authorizedScopes () {
      return oauth.authorizedScope?.split(' ') || []
    },
    walletUrl () {
     return window.env.BORUTA_OAUTH_BASE_URL +
      '/accounts/wallet'
    },
    presentationUrl () {
      if (this.presentationRedirectUri.startsWith('http')) {
        return window.env.BORUTA_OAUTH_BASE_URL +
          `/oauth/authorize?client_id=00000000-0000-0000-0000-000000000001&redirect_uri=${this.presentationRedirectUri}&scope=BorutaCredentialJwtVc&response_type=id_token vp_token&client_metadata={}`
      } else {
        return window.env.BORUTA_OAUTH_BASE_URL +
          `/oauth/authorize?client_id=00000000-0000-0000-0000-000000000001&redirect_uri=${this.presentationRedirectUri}&scope=BorutaCredentialJwtVc&response_type=vp_token&client_metadata={}`
      }
    },
    walletInitiatedPresentationUrl () {
      return window.env.BORUTA_OAUTH_BASE_URL +
        `/oauth/authorize?client_id=00000000-0000-0000-0000-000000000001&redirect_uri=${this.presentationRedirectUri}&&response_type=id_token vp_token&client_metadata={}`
    },
    preauthorizeUrl () {
     return window.env.BORUTA_OAUTH_BASE_URL +
      `/oauth/authorize?client_id=00000000-0000-0000-0000-000000000001&redirect_uri=${this.presentationRedirectUri}&response_type=id_token urn%3Aietf%3Aparams%3Aoauth%3Aresponse-type%3Apre-authorized_code&client_metadata={}&state=qrm0c4xm`
    },
    presentationPreauthorizeUrl () {
     return window.env.BORUTA_OAUTH_BASE_URL +
      `/oauth/authorize?client_id=00000000-0000-0000-0000-000000000001&redirect_uri=${this.presentationRedirectUri}&response_type=vp_token urn%3Aietf%3Aparams%3Aoauth%3Aresponse-type%3Apre-authorized_code&client_metadata={}&state=qrm0c4xm&scope=BorutaCredentialJwtVc`
    }
  },
  methods: {
    setRequestedScope () {
      oauth.setRequestedScope(this.selectedAdminScopes)
    },
    selectAllScopes () {
      this.selectedAdminScopes = this.adminScopes.map(({ name }) => name)
      this.setRequestedScope()
    },
    selectNoScopes () {
      this.selectedAdminScopes = []
      this.setRequestedScope()
    },
    login () {
      oauth.login()
    }
  }
}
</script>

<style scoped lang="scss">
.scope.authorized {
  font-weight: bold;
}
.scope-name {
  display: block;
  font-size: .85em;
  margin-top: .25rem;
}
</style>
