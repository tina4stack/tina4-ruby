# Set Up Tina4 GraphQL Endpoint

Create a GraphQL API endpoint with a schema, resolvers and the built-in route.

## Instructions

1. Create one `Tina4::GraphQL` engine and define types, queries and mutations on `gql.schema`
2. Register the built-in route with `gql.register_route` - do not hand-write a POST route
3. Check access inside the resolvers that need a user

## Schema, resolvers and route (`src/app/graphql_schema.rb`)

```ruby
require_relative "../orm/user"

GQL = Tina4::GraphQL.new

GQL.schema.add_type("User", {
  "id" => "ID",
  "name" => "String",
  "email" => "String"
})

# add_query(name, args, return_type) { |root, args, ctx| ... }
GQL.schema.add_query("user", { "id" => "ID!" }, "User") do |_root, args, _ctx|
  User.find(args["id"])
end

GQL.schema.add_query("users", { "limit" => "Int", "offset" => "Int" }, "[User]") do |_root, args, _ctx|
  User.all(limit: args.fetch("limit", 20), offset: args.fetch("offset", 0))
end

GQL.schema.add_mutation("createUser", { "name" => "String!", "email" => "String!" }, "User") do |_root, args, ctx|
  # The route is public: a resolver that needs a user checks the request itself.
  payload = Tina4::Auth.authenticate_request(ctx[:request].headers)
  raise "Not authorised" unless payload

  User.create({ "name" => args["name"], "email" => args["email"] })
end

# POST /graphql (queries + mutations) and GET /graphql (GraphiQL, queries only).
# The path defaults to TINA4_GRAPHQL_ENDPOINT, else /graphql.
GQL.register_route("/graphql")
```

## Auto-generate the schema from ORM models

```ruby
gql = Tina4::GraphQL.new
gql.schema.from_orm(Product)   # Product type, product(id), products(limit, offset),
                               # createProduct, updateProduct, deleteProduct
gql.register_route
```

Resolvers can also be registered before the engine exists:

```ruby
Tina4::GraphQL.resolve("Query", "userByEmail") do |_root, args, _ctx|
  User.where("email = ?", [args["email"]]).first
end
```

## What the built-in route does

- `POST` is public, as in Python, PHP and Node.js. It takes a request only when the media type
  (the part of `Content-Type` before any `;`) is exactly `application/json`; anything else is 415.
- It keeps CSRF protection: with `TINA4_CSRF` on, a browser POST needs a form token
  (`X-Form-Token`) and an API client its bearer token.
- `GET` runs queries only; a mutation over GET is refused.
- The resolver context is `{ request: request }`: read headers, the session or the token from it.

## GraphQL query syntax reference

```graphql
# Simple query
{ users { id name email } }

# Named query with variables
query GetUser($id: ID!) {
    user(id: $id) { id name email }
}

# Mutation
mutation CreateUser($name: String!, $email: String!) {
    createUser(name: $name, email: $email) { id name }
}

# Aliases
{ first: user(id: 1) { name } second: user(id: 2) { name } }

# Fragments
fragment UserFields on User { id name email }
query { user(id: 1) { ...UserFields } }

# Directives
query ($showEmail: Boolean!) {
    user(id: 1) { name email @include(if: $showEmail) }
}
```

## Key rules

- Put the schema in `src/app/`, not in a route file
- Resolvers take `|root, args, ctx|`; `ctx[:request]` is the request
- Use the built-in route; a hand-written POST route has neither the JSON-only check nor the GET mutation refusal
- A selection set returns only the fields the type declares, whatever the resolver returns
