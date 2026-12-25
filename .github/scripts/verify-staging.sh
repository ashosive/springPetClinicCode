#!/usr/bin/env bash
set -euo pipefail

: "${IMAGE:?Set IMAGE to the expected PetClinic image tag}"
: "${KIND_CLUSTER_NAME:?Set KIND_CLUSTER_NAME to the staging cluster name}"
test "$(kubectl config current-context)" = "kind-$KIND_CLUSTER_NAME"

kubectl get nodes
kubectl get pods -l 'app in (demo-db,petclinic)' -o wide
pod_name="$(kubectl get pods -l app=petclinic -o json | jq -er '
  first(.items[]
    | select(.metadata.deletionTimestamp == null)
    | select(any(.status.containerStatuses[]?; .name == "workload" and .ready))
    | .metadata.name)
')"
running_image="$(kubectl get pod "$pod_name" \
  -o jsonpath='{.spec.containers[?(@.name=="workload")].image}')"
image_id="$(kubectl get pod "$pod_name" \
  -o jsonpath='{.status.containerStatuses[?(@.name=="workload")].imageID}')"
printf 'Running pod: %s\nExpected image: %s\nRunning pod image: %s\nRuntime image ID: %s\n' \
  "$pod_name" "$IMAGE" "$running_image" "$image_id"
test "$running_image" = "$IMAGE"
test -n "$image_id"

query_postgres() {
  kubectl exec deployment/demo-db -- sh -ec \
    'exec psql -X -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -At -c "$1"' \
    sh "$1"
}

table_count="$(query_postgres "
  SELECT count(*)
  FROM information_schema.tables
  WHERE table_schema = 'public' AND table_type = 'BASE TABLE'
    AND table_name IN ('vets', 'specialties', 'vet_specialties', 'types', 'owners', 'pets', 'visits');
")"
if [[ "$table_count" != 7 ]]; then
  printf 'Expected all seven PetClinic tables in PostgreSQL, found %s.\n' "$table_count" >&2
  exit 1
fi
echo 'All seven PetClinic tables were initialized in PostgreSQL.'

postgres_vets="$(query_postgres "
  SELECT COALESCE(json_agg(
    json_build_object('id', id, 'firstName', first_name, 'lastName', last_name) ORDER BY id
  ), '[]'::json)
  FROM public.vets;
")"
if ! jq -e 'length > 0' <<< "$postgres_vets" >/dev/null; then
  echo 'PostgreSQL has no seeded veterinarian records.' >&2
  exit 1
fi

kubectl port-forward service/petclinic 18080:80 &
port_forward_pid=$!
trap 'kill "$port_forward_pid" 2>/dev/null || true' EXIT

if ! curl --fail --silent --retry 10 --retry-connrefused \
    --retry-delay 1 --max-time 5 --header 'Accept: application/json' \
    http://127.0.0.1:18080/vets |
    jq -e --argjson expected "$postgres_vets" \
      '(.vetList | map({id, firstName, lastName}) | sort_by(.id)) == $expected' >/dev/null; then
  echo 'PetClinic /vets did not return the veterinarian records read from PostgreSQL.' >&2
  exit 1
fi
echo 'PetClinic /vets returned the veterinarian records read directly from PostgreSQL.'