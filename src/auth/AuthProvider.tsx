import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from 'react'
import type { User } from '@supabase/supabase-js'

import { conservarSiIgual } from '../lib/cargaCoalescida'
import { supabase } from '../lib/supabase'
import {
  AuthContext,
  type Perfil,
} from './auth-context'

export function AuthProvider({ children }: { children: ReactNode }) {
  const [user, setUser] = useState<User | null>(null)
  const [perfil, setPerfil] = useState<Perfil | null>(null)
  const [loading, setLoading] = useState(true)

  const cargaPerfil = useRef<{ userId: string; carga: Promise<void> } | null>(null)

  const consultarPerfil = useCallback(async (userId: string) => {
    const { data, error } = await supabase
      .from('perfiles')
      .select(
        'id, username, nombre, rol, porcentaje_mecanico, activo'
      )
      .eq('id', userId)
      .single()

    if (error) {
      throw error
    }

    if (!data.activo) {
      await supabase.auth.signOut({
        scope: 'local',
      })
      throw new Error('Esta cuenta se encuentra desactivada')
    }

    // Al volver a la pestaña se revalida; si nada cambió, no se vuelve a pintar.
    setPerfil((anterior) =>
      conservarSiIgual<Perfil | null>(anterior, data as Perfil))
  }, [])

  // El arranque, el inicio de sesión y los eventos de auth comparten la consulta.
  const cargarPerfil = useCallback((userId: string) => {
    if (cargaPerfil.current?.userId === userId) {
      return cargaPerfil.current.carga
    }

    const carga = consultarPerfil(userId).finally(() => {
      if (cargaPerfil.current?.carga === carga) {
        cargaPerfil.current = null
      }
    })

    cargaPerfil.current = { userId, carga }
    return carga
  }, [consultarPerfil])

  const guardarUsuario = useCallback((siguiente: User) => {
    setUser((anterior) =>
      anterior?.id === siguiente.id &&
      anterior.updated_at === siguiente.updated_at
        ? anterior
        : siguiente)
  }, [])

  useEffect(() => {
    async function inicializar() {
      try {
        const {
          data: { session },
        } = await supabase.auth.getSession()

        if (session?.user) {
          guardarUsuario(session.user)
          await cargarPerfil(session.user.id)
        }
      } catch (error) {
        console.error(error)
        setUser(null)
        setPerfil(null)
      } finally {
        setLoading(false)
      }
    }

    void inicializar()

    const {
      data: { subscription },
    } = supabase.auth.onAuthStateChange((_event, session) => {
      if (!session?.user) {
        setUser(null)
        setPerfil(null)
        return
      }

      guardarUsuario(session.user)

      void cargarPerfil(session.user.id).catch(async (error) => {
        console.error(error)
        setPerfil(null)
        await supabase.auth.signOut({
          scope: 'local',
        })
      })
    })

    return () => subscription.unsubscribe()
  }, [cargarPerfil, guardarUsuario])

  const login = useCallback(async function login(username: string, password: string) {
    const usuario = username.trim().toLowerCase()

    if (!usuario) {
      throw new Error('Ingresa el nombre de usuario')
    }

    /*
     * El trabajador nunca ve ni utiliza este correo.
     * Es únicamente la identidad interna utilizada por Supabase Auth.
     */
    const emailInterno = `${usuario}@megamotos.invalid`

    const { data, error } = await supabase.auth.signInWithPassword({
      email: emailInterno,
      password,
    })

    if (error) {
      throw new Error('Usuario o contraseña incorrectos')
    }

    if (!data.user) {
      throw new Error('No fue posible iniciar sesión')
    }

    guardarUsuario(data.user)

    try {
      await cargarPerfil(data.user.id)
    } catch (error) {
      await supabase.auth.signOut({
        scope: 'local',
      })
      throw error
    }
  }, [cargarPerfil, guardarUsuario])

  const logout = useCallback(async () => {
    await supabase.auth.signOut({
      scope: 'local',
    })

    setUser(null)
    setPerfil(null)
  }, [])

  const valor = useMemo(
    () => ({ user, perfil, loading, login, logout }),
    [user, perfil, loading, login, logout],
  )

  return (
    <AuthContext.Provider
      value={valor}
    >
      {children}
    </AuthContext.Provider>
  )
}
