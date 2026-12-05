<template>
  <div class="ui claim segment">
    <i class="ui large close icon" @click="deleteVerifiableCredentialClaim(credential, claim)"></i>
    <h5>Claim definition</h5>
    <div class="field" :class="{ 'error': errors?.verifiable_credentials }">
      <label>Type</label>
      <select v-model="claim.type">
        <option :value="undefined" disabled>Select a claim type</option>
        <optgroup label="attribute">
          <option :value="type" v-for="type in attributeClaimTypes">{{ type }}</option>
        </optgroup>
        <optgroup label="object">
          <option :value="type" v-for="type in objectClaimTypes">{{ type }}</option>
        </optgroup>
        <optgroup label="array">
          <option :value="type" v-for="type in arrayClaimTypes">{{ type }}</option>
        </optgroup>
      </select>
    </div>
    <div v-if="isAttribute">
      <div class="field" :class="{ 'error': errors?.verifiable_credentials }">
        <label>Name</label>
        <input :disabled="claim.freeze" type="text" v-model="claim.name" placeholder="family_name">
      </div>
      <div class="field" :class="{ 'error': errors?.verifiable_credentials }">
        <label>Label</label>
        <input :disabled="claim.freeze" type="text" v-model="claim.label" placeholder="Family name">
      </div>
      <div class="field" :class="{ 'error': errors?.verifiable_credentials }">
        <label>Pointer</label>
        <input type="text" v-model="claim.pointer" placeholder="family_name">
      </div>
      <div class="field" :class="{ 'error': errors?.verifiable_credentials }">
        <label>Default value</label>
        <input type="text" v-model="claim.default_value" placeholder="Used when the referenced value is missing or empty">
      </div>
      <div class="field" v-if="format === 'vc+sd-jwt'" :class="{ 'error': errors?.verifiable_credentials }">
        <label>Claim status TTL <i>(in seconds)</i></label>
        <input type="text" inputmode="numeric" pattern="[1-9][0-9]*" v-model="claim.expiration" placeholder="3784320000">
      </div>
    </div>
    <div v-if="isObject">
      <div class="field" :class="{ 'error': errors?.verifiable_credentials }">
        <label>Name</label>
        <input :disabled="claim.freeze" type="text" v-model="claim.name" placeholder="family_name">
      </div>
      <div class="field">
        <h5>Subclaims</h5>
        <div v-for="childClaim in claim.claims">
          <VerifiableCredentialClaim :format="format" :credential="claim" :claim="childClaim" :errors="errors"></VerifiableCredentialClaim>
        </div>
        <div class="field">
          <a class="ui tertiary fluid button" @click="addChildClaim(claim)">Add a claim</a>
        </div>
      </div>
    </div>
    <div v-if="isArray">
      <div class="field" :class="{ 'error': errors?.verifiable_credentials }">
        <label>Name</label>
        <input :disabled="claim.freeze" type="text" v-model="claim.name" placeholder="family_name">
      </div>
      <div class="field">
        <h5>Items</h5>
        <div v-for="childItem in claim.items">
          <VerifiableCredentialClaim :format="format" :credential="claim" :claim="childItem" :errors="errors"></VerifiableCredentialClaim>
        </div>
        <div class="field">
          <a class="ui tertiary fluid button" @click="addChildItem(claim)">Add a claim</a>
        </div>
      </div>
    </div>
  </div>
</template>

<script>
import { Claim } from '../models/backend.model'

export default {
  name: 'verifiable-credential-claim',
  props: ['credential', 'claim', 'errors', 'format'],
  data () {
    return {
      attributeClaimTypes: Claim.attributeTypes,
      objectClaimTypes: Claim.objectTypes,
      arrayClaimTypes: Claim.arrayTypes
    }
  },
  computed: {
    isAttribute () {
      return this.claim.isAttribute
    },
    isObject () {
      return this.claim.isObject
    },
    isArray () {
      return this.claim.isArray
    }
  },
  methods: {
    deleteVerifiableCredentialClaim (credential, claim) {
      const collection = credential.claims.includes(claim)
        ? credential.claims
        : credential.items

      collection.splice(collection.indexOf(claim), 1)
    },
    addChildClaim(claim) {
      claim.claims.push(
        Claim.build('attribute')
      )
    },
    addChildItem(claim) {
      claim.items.push(
        Claim.build('attribute')
      )
    }
  },
  watch: {
    'claim.type': function (claimType) {
      this.claim.assignType(claimType)
    }
  }
}
</script>

<style lang="scss" scoped>
.claim.segment {
  .field {
    margin-bottom: 1em!important;
  }
  .close.icon {
    position: absolute;
    cursor: pointer;
    top: 1.17em;
    right: .5em;
  }
}
</style>
