cuda_tile.module @m {
  entry @fp8_mxfp8_gemm_llm_bf16(%arg0: tile<ptr<f8E4M3FN>>, %arg1: tile<ptr<f8E4M3FN>>, %arg2: tile<ptr<f8E8M0FNU>>, %arg3: tile<ptr<f8E8M0FNU>>, %arg4: tile<ptr<bf16>>) {
    %0 = make_token : token
    %1 = constant <f32: 0.0> : tile<128x128xf32>
    %2 = constant <i32: 0> : tile<i32>
    %3 = constant <i32: 32> : tile<i32>
    %4 = constant <i32: 1> : tile<i32>
    %5 = for %6 in (%2 to %3, step %4) : tile<i32> iter_values(%7 = %1) -> (tile<128x128xf32>) {
      %8 = assume div_by<16>, %arg0 : tile<ptr<f8E4M3FN>>
      %9 = make_tensor_view %8, shape = [1024, 4096], strides = [4096, 1] : tensor_view<1024x4096xf8E4M3FN, strides=[4096, 1]>
      %10 = make_partition_view %9 : partition_view<tile=(128x128), padding_value = zero, tensor_view<1024x4096xf8E4M3FN, strides=[4096, 1]>, dim_map=[0, 1]>
      %11, %12, %13 = get_tile_block_id : tile<i32>
      %14, %15 = load_view_tko weak %10[%11, %6] token=%0 : partition_view<tile=(128x128), padding_value = zero, tensor_view<1024x4096xf8E4M3FN, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<128x128xf8E4M3FN>, token
      %16 = assume div_by<16>, %arg1 : tile<ptr<f8E4M3FN>>
      %17 = make_tensor_view %16, shape = [4096, 4096], strides = [4096, 1] : tensor_view<4096x4096xf8E4M3FN, strides=[4096, 1]>
      %18 = make_partition_view %17 : partition_view<tile=(128x128), padding_value = zero, tensor_view<4096x4096xf8E4M3FN, strides=[4096, 1]>, dim_map=[0, 1]>
      %19, %20, %21 = get_tile_block_id : tile<i32>
      %22, %23 = load_view_tko weak %18[%6, %20] token=%0 : partition_view<tile=(128x128), padding_value = zero, tensor_view<4096x4096xf8E4M3FN, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<128x128xf8E4M3FN>, token
      %24 = assume div_by<16>, %arg2 : tile<ptr<f8E8M0FNU>>
      %25 = make_tensor_view %24, shape = [1024, 128], strides = [128, 1] : tensor_view<1024x128xf8E8M0FNU, strides=[128, 1]>
      %26 = make_partition_view %25 : partition_view<tile=(128x4), padding_value = zero, tensor_view<1024x128xf8E8M0FNU, strides=[128, 1]>, dim_map=[0, 1]>
      %27, %28 = load_view_tko weak %26[%11, %6] token=%0 : partition_view<tile=(128x4), padding_value = zero, tensor_view<1024x128xf8E8M0FNU, strides=[128, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<128x4xf8E8M0FNU>, token
      %29 = assume div_by<16>, %arg3 : tile<ptr<f8E8M0FNU>>
      %30 = make_tensor_view %29, shape = [128, 4096], strides = [4096, 1] : tensor_view<128x4096xf8E8M0FNU, strides=[4096, 1]>
      %31 = make_partition_view %30 : partition_view<tile=(4x128), padding_value = zero, tensor_view<128x4096xf8E8M0FNU, strides=[4096, 1]>, dim_map=[0, 1]>
      %32, %33 = load_view_tko weak %31[%6, %20] token=%0 : partition_view<tile=(4x128), padding_value = zero, tensor_view<128x4096xf8E8M0FNU, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<4x128xf8E8M0FNU>, token
      %34 = mmaf_scaled %14, %22, %7, %27, %32 : tile<128x128xf8E4M3FN>, tile<128x128xf8E4M3FN>, tile<128x128xf32>, tile<128x4xf8E8M0FNU>, tile<4x128xf8E8M0FNU>
      continue %34 : tile<128x128xf32>
    }
    %35 = ftof %5 rounding<nearest_even> : tile<128x128xf32> -> tile<128x128xbf16>
    %36 = assume div_by<16>, %arg4 : tile<ptr<bf16>>
    %37 = make_tensor_view %36, shape = [1024, 4096], strides = [4096, 1] : tensor_view<1024x4096xbf16, strides=[4096, 1]>
    %38 = make_partition_view %37 : partition_view<tile=(128x128), padding_value = zero, tensor_view<1024x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>
    %39, %40, %41 = get_tile_block_id : tile<i32>
    %42, %43, %44 = get_tile_block_id : tile<i32>
    %45 = store_view_tko weak %35, %38[%39, %43] token=%0 : tile<128x128xbf16>, partition_view<tile=(128x128), padding_value = zero, tensor_view<1024x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
